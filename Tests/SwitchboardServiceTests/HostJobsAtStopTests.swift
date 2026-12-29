import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let id = "s1"
private let mini = SiteKey.host("mini")
private let claude = BackgroundJobCountTests.claude

/// The background jobs that sbd counts at a Stop, and the merge that waits until sbd has counted them (#802).
@Suite(.timeLimit(.minutes(1))) struct HostJobsAtStopTests {
  // MARK: Fixtures

  /// A process read of a host.
  enum Read: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case noJob, oneJob, claudeGone, paneDead
    /// The pane is alive and sbd matches no claude. The pane's shell has no child, or one child.
    case shellAlone, shellWithChild

    var processes: ProcessTable {
      switch self {
      case .oneJob: BackgroundJobCountTests.table([(400, claude, 400, BackgroundJobCountTests.untilLoop)])
      case .shellAlone: ProcessTable.parse("100 1 100 -zsh\n")
      case .noJob, .claudeGone, .paneDead, .shellWithChild: BackgroundJobCountTests.table([])
      }
    }
  }

  /// What the `background_tasks` of a Stop holds.
  enum Listed: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case noList, nothing, shell, monitor, subagent

    var tasks: JSON? {
      switch self {
      case .noList: nil
      case .nothing: []
      case .shell, .monitor, .subagent: [["id": "b1", "status": "running", "type": .string(rawValue)]]
      }
    }
  }

  /// A session on the connected host mini, in a turn, with an open PR that is ready to merge.
  private struct Bench {
    let service: Service
    let epoch: Int

    var jobs: Int? { service.queue.sync { service.entries[id]?.facts.jobs } }
    var unreadSince: Int64? { service.queue.sync { service.entries[id]?.jobsUnreadSince } }

    /// Installs a read of mini that began at `at`.
    func read(_ read: Read, at: Int64) {
      service.queue.sync {
        var s = Service.Snapshot()
        s.taken = at
        s.readAt = at
        s.connection = epoch
        s.processes = read.processes
        if read != .claudeGone {
          s.panes[service.paneName(id, .claude)] = PaneRow(pid: 100, dead: read == .paneDead, clients: 0)
        }
        if read == .noJob || read == .oneJob { s.claudePids[id] = claude }
        service.install(s, onSite: mini)
      }
    }

    /// Applies a hook that the host's shim sent when the host's clock read `clock`.
    func hook(_ kind: String, _ fields: [String: JSON] = [:], clock: Int64 = nowMs()) throws {
      let digits = String(clock * 1_000_000)
      let hookId = try #require(
        HostEventID(
          "\(String(repeating: "0", count: 20 - digits.count))\(digits)-77-\(kind == "Stop" ? "a1b2" : "c3d4")")
      )
      let payload = JSON.object(
        ["hook_event_name": .string(kind), "session_id": "u-s1"].merging(fields) { $1 })
      let applied = try onQueue(service) { try service.applyHostEvent(id, hookId, payload) != nil }
      try #require(applied)
    }

    /// Ends the turn, and returns the time from which sbd holds the count as unread.
    @discardableResult
    func stop(_ listed: Listed) throws -> Int64 {
      try sendStop(listed)
      return try #require(unreadSince)
    }

    /// Sends a Stop, which is a subagent's when `agent` is set.
    func sendStop(_ listed: Listed, agent: String? = nil) throws {
      var fields: [String: JSON] = ["last_assistant_message": "Done."]
      fields["background_tasks"] = listed.tasks
      fields["agent_id"] = agent.map(JSON.string)
      try hook("Stop", fields)
    }

    func record(_ kind: String, _ data: JSON = [:]) { service.queue.sync { _ = service.record(id, kind, data) } }

    /// Ends the turn the way `end` names, with no Stop.
    func endTurn(_ end: TurnEnd) throws {
      switch end {
      case .stopFailure: try hook("StopFailure", ["error": "server_error"])
      case .idle: record("idle")
      case .idlePrompt: record("Notification", ["notification_type": "idle_prompt"])
      case .blockedPrompt: record("skill_blocked", ["skill": "go", "via": "prompt"])
      case .denied: try answerPermissionCard(["behavior": "deny"])
      case .interrupted: try answerPermissionCard(["interrupted": true])
      }
    }

    /// Opens a permission card and answers it with `answer`.
    func answerPermissionCard(_ answer: [String: JSON]) throws {
      record("answered", .object(answer.merging(["card": try openPermissionCard()]) { $1 }))
    }

    /// Opens a permission card and returns its id.
    func openPermissionCard() throws -> JSON {
      record("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "make test"]])
      return .number(Double(try #require(service.queue.sync { service.entries[id]?.facts.cards.last?.id })))
    }

    /// Counts a read that began after `since`, which ends the wait for a read.
    func countLaterRead(_ later: Read, after since: Int64) throws {
      read(later, at: since + 1)
      try tick()
      try #require(unreadSince == nil)
    }

    /// Applies `event` with no turn on record, as when sbd missed the hooks that start the turn. It returns the time
    /// from which sbd held the count as unread before the event, or 0. While a card is open, any other event of the
    /// session moves that time, so the caller compares with it.
    @discardableResult
    func apply(_ event: Late) throws -> Int64 {
      var card: JSON = .null
      if event.atCard {
        card = try openPermissionCard()
        // The PermissionRequest starts a wait of its own.
        read(.noJob, at: (unreadSince ?? nowMs()) + 1)
        try tick()
      }
      let before = unreadSince ?? 0
      #expect(waitUntil(seconds: 5) { nowMs() > before })
      switch event {
      case .idlePrompt, .idlePromptAtCard: record("Notification", ["notification_type": "idle_prompt"])
      case .idle: record("idle")
      case .postToolUse: try hook("PostToolUse", ["tool_name": "Bash"])
      case .subagentPostToolUse: try hook("PostToolUse", ["tool_name": "Bash", "agent_id": "a1"])
      case .sessionStart: try hook("SessionStart", ["source": "resume"])
      case .dialogAllowed: record("dialog_closed", ["card": card, "allowed": true])
      case .allow: record("answered", ["card": card, "behavior": "allow"])
      case .deny: record("answered", ["card": card, "behavior": "deny"])
      case .denyWithMessage: record("answered", ["card": card, "behavior": "deny", "message": "Run make."])
      case .denyThatContinues: record("answered", ["card": card, "behavior": "deny", "continues": true])
      case .interrupted: record("answered", ["card": card, "interrupted": true])
      }
      return before
    }

    /// Builds the session from the store as a start of sbd does.
    func restart() throws {
      service.queue.sync { service.entries = [:] }
      try onLargeStack { try service.load() }
      service.queue.sync {}
    }

    func tick() throws { try service.tickKeepingPanes() }

    var live: Bool { service.queue.sync { service.entries[id]?.facts.live == true } }

    /// How many times sbd recorded that claude exited.
    func exits() throws -> Int {
      try service.queue.sync { try service.store.events(session: id, kinds: ["exited"]).count }
    }

    /// Starts a turn of a claude that something other than sbd started in the pane.
    func startOnHost(clock: Int64 = nowMs()) throws {
      try hook("SessionStart", ["source": "resume"], clock: clock)
      record("UserPromptSubmit", ["prompt": "Run it."])
    }

    var admission: Admission { Admission(service) }

    /// Ends the time in which claude may still report the job that ended. No merge is ready in that time.
    func passJobReport() { service.queue.sync { service.entries[id]?.facts.jobsEndedAt = 1 } }

    /// Whether the tick would stop the idle claude an hour from now.
    func idleStopDue() throws -> Bool {
      try service.queue.sync {
        let e = try #require(service.entries[id])
        let now = nowMs() + 3_600_000
        return service.stopPolicy.idleStopDue(
          service.stopInput(e, jobs: service.jobCount(id, claude), now: now), now: now)
      }
    }

    /// The claudes that sbd would stop, `ms` from now, for the queued start of another session on mini. The host's
    /// live cap is 1. The default is past the time in which claude may still report a job that ended.
    func stopsForAnotherStart(in ms: Int64 = 60_000) -> [String] {
      service.queue.sync {
        var other = Service.Entry(session: hostSession("s2"))
        other.queuedSince = nowMs()
        service.entries["s2"] = other
        defer { service.entries["s2"] = nil }
        return service.livePlan(onHost: "mini", now: nowMs() + ms).stops
      }
    }
  }

  /// `Service.MergeAdmission` without its values.
  private enum Admission: Equatable {
    case busy, notReady, jobsUnread, ready

    init(_ service: Service) {
      self = service.queue.sync {
        switch service.mergeAdmission(id) {
        case .busy: .busy
        case .notReady: .notReady
        case .jobsUnread: .jobsUnread
        case .ready: .ready
        }
      }
    }
  }

  /// How a turn ends without a Stop.
  enum TurnEnd: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case stopFailure, idle, idlePrompt, blockedPrompt, denied, interrupted
  }

  /// An event that arrives while the facts show no turn.
  enum Late: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case idlePrompt, idle, postToolUse, idlePromptAtCard, dialogAllowed
    case allow, deny, denyWithMessage, denyThatContinues, interrupted
    case subagentPostToolUse, sessionStart

    /// A subagent's hooks could keep the wait ahead of every read. A SessionStart starts no job.
    var startsWait: Bool { self != .subagentPostToolUse && self != .sessionStart }
    /// Whether the event arrives while a permission card is open.
    var atCard: Bool {
      ![.idlePrompt, .idle, .postToolUse, .subagentPostToolUse, .sessionStart].contains(self)
    }
  }

  private static func hostSession(_ id: String) -> Session {
    var s = Session(id: id, name: id, cwd: "/srv/repo", claudeSessionId: "u-\(id)", created: 5)
    s.host = "mini"
    s.started = true
    return s
  }

  /// Starts a turn of the session, whose open PR is ready to merge. With `started` false, sbd launched claude and its
  /// SessionStart never arrived.
  private static func startTurn(_ service: Service, started: Bool = true) throws {
    let pr = try JSON(encoding: readyPR())
    service.queue.sync {
      if started {
        service.record(id, "SessionStart", ["source": "startup"])
      } else {
        service.record(id, "started")
      }
      service.record(id, "UserPromptSubmit", ["prompt": "Fix it."])
      service.record(id, "pr", ["pr": pr, "comments": []])
    }
  }

  private func withHostTurn(started: Bool = true, _ body: (Bench) throws -> Void) throws {
    // No gh, so a merge that a broken guard admits reaches no network. No summary, because its late write to the store
    // would run at the same time as the load in `restart`.
    let config: [String: JSON] = [
      "github": ["gh": "/usr/bin/false", "url": "http://127.0.0.1:9", "pollSeconds": 0], "triage": ["enabled": false],
    ]
    try withReadyService(host: ["liveCap": 1], config: config) { _, service, facts in
      let s = Self.hostSession(id)
      try service.queue.sync {
        try service.addEntry(s)
        service.siteStates[mini, default: SiteState()].reconciledOn = facts.epoch
        // The tick starts no read of its own while one runs, so only `read` changes the snapshot.
        service.siteStates[mini]?.reading = true
      }
      try Self.startTurn(service, started: started)
      try body(Bench(service: service, epoch: facts.epoch))
    }
  }

  // MARK: The Stop

  @Test(arguments: [Listed.shell, .monitor])
  func aStopRecordsTheListedJobThatTheLastReadMissed(_ listed: Listed) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)

      try b.stop(listed)

      #expect(b.jobs == 1)
      #expect(b.admission == .notReady)
    }
  }

  /// A listed job that the read also shows counts once.
  @Test(arguments: [Listed.noList, .nothing, .subagent, .shell])
  func aStopKeepsTheOneJobOfTheLastRead(_ listed: Listed) throws {
    try withHostTurn { b in
      b.read(.oneJob, at: nowMs() - 5_000)

      try b.stop(listed)

      #expect(b.jobs == 1)
      #expect(b.admission == .notReady)
    }
  }

  @Test(arguments: [Listed.noList, .nothing, .subagent])
  func noMergeIsAdmittedAfterAStopWithoutAJobUntilALaterRead(_ listed: Listed) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)

      let since = try b.stop(listed)

      #expect(b.jobs == 0)
      #expect(b.admission == .jobsUnread)

      b.read(.noJob, at: since + 1)
      try b.tick()

      #expect(b.unreadSince == nil)
      #expect(b.admission == .ready)
    }
  }

  @Test func theMergeRequestIsRefusedWhileTheJobsAreUnread() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      try b.stop(.noList)

      let reply = b.service.handleOnLargeStack(Request(op: "merge", args: ["session": .string(id)]))

      #expect(!reply.ok)
      #expect(reply.error?.contains("background job") == true, "\(reply)")
      #expect(reply.error?.contains("in a few seconds") == true, "\(reply)")
      #expect(try b.service.queue.sync { try b.service.store.events(session: id, kinds: ["merge"]) }.isEmpty)
    }
  }

  // MARK: Turns that end without a Stop

  @Test(arguments: ["StopFailure", "idle"])
  func aTurnThatEndsWithoutAStopAdmitsNoMergeUntilALaterRead(_ kind: String) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)

      if kind == "idle" {
        b.service.queue.sync { _ = b.service.record(id, kind) }
      } else {
        try b.hook(kind, ["error": "server_error"])
      }
      let since = try #require(b.unreadSince)
      b.read(.noJob, at: since)
      try b.tick()

      #expect(b.admission == .jobsUnread)

      b.read(.oneJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 1)
      #expect(b.unreadSince == nil)
      #expect(b.admission == .notReady)
    }
  }

  /// Each end of a turn starts the wait for a read, whichever event ends it.
  @Test(arguments: TurnEnd.allCases)
  func eachEndOfATurnWaitsForALaterRead(_ end: TurnEnd) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)

      try b.endTurn(end)
      let since = try #require(b.unreadSince)
      b.read(.oneJob, at: since)
      try b.tick()

      #expect(b.jobs == 0)
      #expect(b.unreadSince == since)

      b.read(.oneJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 1)
      #expect(b.unreadSince == nil)
    }
  }

  @Test(arguments: [("PostToolUse", nil), ("Stop", "a1")] as [(String, String?)])
  func anEventThatEndsNoTurnStartsNoWaitForARead(_ kind: String, _ agent: String?) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)

      var fields: [String: JSON] = ["tool_name": "Bash"]
      fields["agent_id"] = agent.map(JSON.string)
      try b.hook(kind, fields)

      #expect(b.unreadSince == nil)
    }
  }

  /// sbd can miss the hooks that start a turn. An event of the main claude, or the end of a card, then shows that
  /// claude ran and could have started a job.
  @Test(arguments: Late.allCases)
  func anEventInATurnWhoseStartSbdMissedWaitsForALaterRead(_ event: Late) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      try b.countLaterRead(.noJob, after: try b.stop(.noList))

      let before = try b.apply(event)

      #expect(((b.unreadSince ?? 0) > before) == event.startsWait)
    }
  }

  /// The allowed command can start a job after the answer.
  @Test func aJobOfACommandAllowedInAMissedTurnKeepsTheMergeBack() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      try b.countLaterRead(.noJob, after: try b.stop(.noList))
      try b.apply(.allow)
      #expect(b.admission == .jobsUnread)

      try b.countLaterRead(.oneJob, after: try #require(b.unreadSince))

      #expect(b.jobs == 1)
      #expect(b.admission == .notReady)
    }
  }

  // MARK: A subagent's Stop

  /// The first list is the main Stop's and the second is the subagent's.
  @Test(arguments: [(Listed.shell, Listed.nothing, 1), (.nothing, .shell, 0), (.noList, .noList, 0)])
  func aSubagentsStopChangesNoCount(_ main: Listed, _ subagent: Listed, _ jobs: Int) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(main)
      #expect(waitUntil(seconds: 5) { nowMs() > since })

      try b.sendStop(subagent, agent: "a1")

      #expect(b.jobs == jobs)
      #expect(b.unreadSince == since)
    }
  }

  // MARK: A claude whose SessionStart never arrived

  /// The Stop records the listed jobs, a read that began at the Stop changes nothing, and a later read replaces them.
  @Test(arguments: [(Listed.shell, 1, Read.noJob), (.nothing, 0, .oneJob), (.noList, 0, .noJob), (.shell, 1, .oneJob)])
  func aStopOfAClaudeThatReportedNoStartRecordsItsJobsUntilALaterRead(_ listed: Listed, _ jobs: Int, _ later: Read)
    throws
  {
    try withHostTurn(started: false) { b in
      b.read(.noJob, at: nowMs() - 5_000)

      let since = try b.stop(listed)
      b.read(later, at: since)
      try b.tick()

      #expect(b.jobs == jobs)
      #expect(b.unreadSince == since)

      b.read(later, at: since + 1)
      try b.tick()

      #expect(b.jobs == (later == .oneJob ? 1 : 0))
      #expect(b.unreadSince == nil)
    }
  }

  /// No exit is on record for a claude that reported no start, so the read itself ends the wait.
  /// With `counted`, the tick counts a job in a read between the Stop and the read without claude, which ends the wait.
  @Test(arguments: [(true, false, Read.claudeGone), (false, true, .claudeGone), (false, false, .paneDead)])
  func aLaterReadWithoutClaudeEndsTheJobsAndTheWait(_ started: Bool, _ counted: Bool, _ gone: Read) throws {
    try withHostTurn(started: started) { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(.shell)
      if counted {
        b.read(.oneJob, at: since + 1)
        try b.tick()
        try #require(b.jobs == 1 && b.unreadSince == nil)
      }

      b.read(gone, at: since + 2)
      try b.tick()

      #expect(b.jobs == 0)
      #expect(b.unreadSince == nil)
      // The `exited` of a claude that reported its start ends the jobs, so no job report holds the merge back.
      if started { #expect(b.admission == .ready) }
    }
  }

  /// A live pane with no claude that sbd matches. A child of the pane's shell can be a claude that sbd does not match,
  /// so only a shell with no child shows that no job runs. With `counted`, the tick counted the Stop's job first.
  @Test(
    arguments: [
      (Read.shellAlone, 1, false, 0), (.shellAlone, 1, true, 0), (.shellAlone, 0, false, 1),
      (.shellWithChild, 1, false, 1), (.shellWithChild, 1, true, 1),
    ] as [(Read, Int64, Bool, Int)])
  func aReadOfALivePaneWithoutClaudeEndsTheJobsOnlyWhenItsShellHasNoChild(
    _ later: Read, _ after: Int64, _ counted: Bool, _ jobs: Int
  ) throws {
    try withHostTurn(started: false) { b in
      b.read(.noJob, at: nowMs() - 5_000)
      var since = try b.stop(.shell)
      if counted {
        try b.countLaterRead(.oneJob, after: since)
        since += 1
      }

      b.read(later, at: since + after)
      try b.tick()

      #expect(b.jobs == jobs)
      #expect(b.unreadSince == (counted || jobs == 0 ? nil : since))
    }
  }

  /// A launch marks the pane alive with no process, and no read has shown the new pane yet.
  @Test func aPaneThatALaunchMarkedAliveEndsNoJobs() throws {
    try withHostTurn(started: false) { b in
      b.read(.noJob, at: nowMs() - 5_000)
      try b.countLaterRead(.oneJob, after: try b.stop(.shell))

      b.service.queue.sync {
        b.service.forgetClaudePid(id)
        b.service.markStarting(b.service.paneName(id, .claude))
      }
      try b.tick()

      #expect(b.jobs == 1)
    }
  }

  @Test func anOlderReadWithoutClaudeKeepsTheJobsOfAClaudeThatReportedNoStart() throws {
    try withHostTurn(started: false) { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(.shell)

      b.read(.claudeGone, at: since)
      try b.tick()

      #expect(b.jobs == 1)
      #expect(b.unreadSince == since)
    }
  }

  /// Between the two hooks of `/clear`, claude runs and is not live. Its SessionStart can get lost.
  @Test func aClaudeBetweenTheHooksOfClearIsCounted() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      try b.hook("SessionEnd", ["reason": "clear"])
      let since = try #require(b.unreadSince)

      b.read(.oneJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 1)
      #expect(b.unreadSince == nil)

      b.read(.noJob, at: since + 2)
      try b.tick()

      #expect(b.jobs == 0)
    }
  }

  // MARK: A restart of sbd

  @Test(arguments: [Listed.noList, .shell])
  func aRestartAdmitsNoMergeUntilALaterRead(_ listed: Listed) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      try b.stop(listed)

      try b.restart()

      let since = try #require(b.unreadSince)
      #expect(b.admission == (listed == .shell ? .notReady : .jobsUnread))

      b.read(.noJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 0)
      #expect(b.unreadSince == nil)
    }
  }

  @Test func aRestartWaitsForNoReadOnceClaudeEnded() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      try b.stop(.noList)
      try b.hook("SessionEnd", ["reason": "other"])

      try b.restart()

      #expect(b.unreadSince == nil)
      #expect(b.admission == .ready)
    }
  }

  /// No read may follow the end of claude, because sbd can close the link of a host where no claude runs.
  @Test(arguments: ["SessionEnd", "stopped", "exited"])
  func theEndOfClaudeEndsTheWaitForARead(_ kind: String) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      try b.stop(.shell)

      b.service.queue.sync { _ = b.service.record(id, kind, ["reason": "other"]) }

      #expect(b.unreadSince == nil)
      #expect(b.jobs == 0)
      #expect(b.admission == .ready)
    }
  }

  // MARK: Reads that began at or before the Stop

  /// When a read that can't show the turn's last job began, in ms before the Stop.
  static let earlierReads: [Int64] = [1_000, 1, 0]

  @Test(arguments: earlierReads, [Listed.shell, .noList])
  func aReadThatBeganAtOrBeforeTheStopChangesNoCountAndAdmitsNoMerge(_ before: Int64, _ listed: Listed) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(listed)

      b.read(.noJob, at: since - before)
      for _ in 0..<2 { try b.tick() }

      #expect(b.jobs == (listed == .shell ? 1 : 0))
      #expect(b.unreadSince == since)
      #expect(b.admission == (listed == .shell ? .notReady : .jobsUnread))
    }
  }

  @Test func anOlderReadDoesNotMakeTheIdleStopDueWhileAListedJobRuns() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(.shell)
      try b.tick()

      #expect(try !b.idleStopDue())

      b.read(.noJob, at: since + 1)
      try b.tick()

      #expect(try b.idleStopDue())
    }
  }

  @Test(arguments: [Listed.shell, .noList])
  func anOlderReadDoesNotFreeTheSlot(_ listed: Listed) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(listed)
      try b.tick()

      #expect(b.stopsForAnotherStart() == [])

      b.read(.noJob, at: since + 1)
      try b.tick()

      // claude may still report the listed job that ended.
      #expect(b.stopsForAnotherStart(in: 0) == (listed == .shell ? [] : [id]))
      #expect(b.stopsForAnotherStart() == [id])
    }
  }

  // MARK: A read that began after the Stop

  @Test func aLaterReadWithoutTheListedJobEndsItAndAdmitsTheMerge() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(.shell)

      b.read(.noJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 0)
      #expect(b.unreadSince == nil)
      b.passJobReport()
      #expect(b.admission == .ready)
    }
  }

  @Test(arguments: [Listed.noList, .nothing, .shell])
  func aLaterReadWithAJobKeepsTheMergeBack(_ listed: Listed) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(listed)

      b.read(.oneJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 1)
      #expect(b.unreadSince == nil)
      #expect(b.admission == .notReady)
    }
  }

  /// The merge stays refused between the arrival of the read and the tick that counts its jobs.
  @Test func aLaterReadAdmitsNoMergeBeforeTheTickCountsItsJobs() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(.noList)

      b.read(.oneJob, at: since + 1)

      #expect(b.admission == .jobsUnread)
    }
  }

  /// The tick records no count while a turn runs, so the wait for a read goes on.
  @Test func aLaterReadDuringTheNextTurnDoesNotEndTheWait() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let since = try b.stop(.noList)
      b.record("UserPromptSubmit", ["prompt": "And this."])

      b.read(.oneJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 0)
      #expect(b.unreadSince == since)
    }
  }

  /// The Mac's clock can go back between a read and the end of a turn. That read then carries a later time.
  @Test func aReadFromBeforeTheStopWithALaterTimeDoesNotEndTheWait() throws {
    try withHostTurn { b in
      let ahead = nowMs() + 60_000
      b.read(.noJob, at: ahead)

      let since = try b.stop(.noList)
      try b.tick()

      #expect(since >= ahead)
      #expect(b.unreadSince == since)
      #expect(b.admission == .jobsUnread)

      b.read(.oneJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 1)
      #expect(b.unreadSince == nil)
    }
  }

  @Test func theNextStopNeedsAReadOfItsOwn() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let first = try b.stop(.noList)
      b.read(.noJob, at: first + 1)
      try b.tick()
      try #require(b.admission == .ready)
      #expect(waitUntil(seconds: 5) { nowMs() > first + 1 })

      let second = try b.stop(.noList)
      try b.tick()

      #expect(second > first)
      #expect(b.admission == .jobsUnread)
    }
  }

  // MARK: A host that sbd has not read

  @Test(arguments: [(Listed.shell, 1), (.nothing, 0), (.noList, 0)])
  func aStopFromAnUnreadHostRecordsTheListedJobs(_ listed: Listed, _ jobs: Int) throws {
    try withHostTurn { b in
      try #require(b.service.queue.sync { b.service.claudeState(id) } == .unknown)

      try b.stop(listed)

      #expect(b.jobs == jobs)
      #expect(b.admission == (jobs == 0 ? .jobsUnread : .notReady))
    }
  }

  /// The link can drop between the tick's check of claude and its count. No snapshot gives no count.
  @Test func anUnreadHostGivesNoCount() throws {
    try withHostTurn { b in
      try #require(b.unreadSince == nil)

      #expect(b.service.queue.sync { b.service.jobCount(id, claude) } == nil)
    }
  }

  @Test func theMergeRequestOnAnUnreadHostPromisesNoReadInAFewSeconds() throws {
    try withHostTurn { b in
      try b.stop(.noList)

      let reply = b.service.handleOnLargeStack(Request(op: "merge", args: ["session": .string(id)]))

      #expect(!reply.ok)
      #expect(reply.error?.contains("once it is connected") == true, "\(reply)")
    }
  }

  @Test(arguments: [Listed.shell, .noList])
  func theFirstReadOfAnUnreadHostCountsOnlyWhenItBeganAfterTheStop(_ listed: Listed) throws {
    try withHostTurn { b in
      let since = try b.stop(listed)
      let recorded = b.jobs

      b.read(.noJob, at: since - 1)
      try b.tick()

      #expect(b.jobs == recorded)
      #expect(b.unreadSince == since)

      b.read(.noJob, at: since + 1)
      try b.tick()

      #expect(b.jobs == 0)
      #expect(b.unreadSince == nil)
    }
  }

  // MARK: A Stop that arrives after the SessionEnd

  /// No read may follow the end of claude, so nothing would clear a job or the wait for a read.
  @Test(arguments: Read.allCases)
  func aLateStopCountsNoJobAndWaitsForNoRead(_ last: Read) throws {
    try withHostTurn { b in
      b.read(last, at: nowMs() - 5_000)
      try b.hook("SessionEnd", ["reason": "other"])

      try b.sendStop(.shell)
      try b.tick()

      #expect(b.jobs == 0)
      #expect(b.unreadSince == nil)
    }
  }

  // MARK: A claude that something other than sbd started

  private static let goneReads: [Read] = [.paneDead, .claudeGone]

  /// Someone respawns the pane on the host, and the new claude's hooks arrive before the next read (#1246).
  @Test(arguments: goneReads, [Listed.shell, .noList])
  func aReadFromBeforeAStartOnTheHostRecordsNoExit(_ gone: Read, _ listed: Listed) throws {
    try withHostTurn { b in
      b.read(gone, at: nowMs() - 5_000)
      try b.tick()
      try #require(try b.exits() == 1)

      try b.startOnHost()
      // A send or an open launches claude only in a stopped pane.
      #expect(b.service.queue.sync { b.service.claudeState(id) } == .starting)
      try b.stop(listed)
      try b.tick()

      #expect(try b.exits() == 1)
      #expect(b.live)
      #expect(b.jobs == (listed == .shell ? 1 : 0))
      #expect(b.admission == (listed == .shell ? .notReady : .jobsUnread))
    }
  }

  /// The read began before the start and its answer arrives after it. The SessionStart carries a
  /// time from a host's clock that is `behind` ms slow. sbd raises it to the time of the session's last event, which is
  /// no later than the read.
  @Test(arguments: goneReads, [Int64(0), 60_000])
  func aReadThatWasUnderWayAtAStartOnTheHostRecordsNoExit(_ gone: Read, behind: Int64) throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let began = nowMs()
      try #require(waitUntil(seconds: 5) { nowMs() > began })
      try b.startOnHost(clock: nowMs() - behind)
      try b.stop(.shell)

      b.read(gone, at: began)
      try b.tick()

      #expect(try b.exits() == 0)
      #expect(b.live)
      #expect(b.jobs == 1)
      #expect(b.admission == .notReady)
    }
  }

  @Test(arguments: goneReads)
  func aReadFromAfterAStartOnTheHostRecordsTheExit(_ gone: Read) throws {
    try withHostTurn { b in
      b.read(gone, at: nowMs() - 5_000)
      try b.tick()
      try b.startOnHost()
      let since = try b.stop(.shell)

      b.read(gone, at: since + 1)
      try b.tick()

      #expect(try b.exits() == 2)
      #expect(!b.live)
      #expect(b.jobs == 0)
      #expect(b.unreadSince == nil)
    }
  }

  /// `/clear` and a compaction send a SessionStart from the claude that sbd already sees. sbd still installs a read
  /// that was under way then, because the read also shows the host's other sessions.
  @Test func aSessionStartOfAClaudeThatTheReadShowsDropsNoRead() throws {
    try withHostTurn { b in
      b.read(.noJob, at: nowMs() - 5_000)
      let began = nowMs() - 1_000

      try b.hook("SessionStart", ["source": "compact"])
      #expect(b.service.queue.sync { b.service.claudeState(id) } == .running(claude))
      b.read(.oneJob, at: began)

      #expect(b.service.queue.sync { b.service.snapshotReadAt(id) } == began)
      #expect(b.service.queue.sync { b.service.paneRow(id, .claude)?.pid } == 100)
      #expect(b.service.queue.sync { b.service.claudeState(id) } == .running(claude))
    }
  }

  // MARK: This Mac

  /// Runs `body` with a session on this Mac, in a turn, whose claude is the process `pid`.
  private func withMacTurn(claude pid: Int, _ body: (SaveBench) throws -> Void) throws {
    let b = try SaveBench()
    try b.add(b.work())
    try Self.startTurn(b.service)
    b.service.queue.sync {
      var s = Service.Snapshot()
      s.taken = nowMs()
      s.readAt = s.taken
      s.panes[b.service.paneName(id, .claude)] = live(pid)
      s.claudePids[id] = pid
      b.service.install(s)
    }
    try body(b)
  }

  private func stopOnThisMac(_ service: Service, _ listed: Listed) throws {
    var payload: [String: JSON] = ["hook_event_name": "Stop", "last_assistant_message": "Done."]
    payload["background_tasks"] = listed.tasks
    let args: JSON = ["session": .string(id), "payload": .object(payload)]
    let recorded = try onQueue(service) { try service.hook(args) != nil }
    try #require(recorded)
  }

  /// Runs `body` with the pid of a shell whose one child leads its own process group, as a background job does.
  private func withShellThatRunsAJob(_ body: (Int) throws -> Void) throws {
    let shell = Process()
    let out = Pipe()
    shell.executableURL = URL(fileURLWithPath: "/bin/sh")
    shell.arguments = ["-c", "set -m; /bin/sleep 60 >/dev/null 2>&1 & echo $!; wait"]
    shell.standardOutput = out
    try shell.run()
    defer {
      kill(shell.processIdentifier, SIGKILL)
      shell.waitUntilExit()
    }
    let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
    let job = try #require(Int32(line.trimmingCharacters(in: .whitespacesAndNewlines)))
    defer { kill(job, SIGKILL) }
    try #require(getpgid(job) == job)
    try body(Int(shell.processIdentifier))
  }

  @Test(arguments: Listed.allCases)
  func aStopOnThisMacCountsNoListedJobAndAdmitsTheMergeAtOnce(_ listed: Listed) throws {
    try withSleepingChild { child in
      try withMacTurn(claude: Int(child.processIdentifier)) { b in
        try stopOnThisMac(b.service, listed)

        let e = try #require(b.service.queue.sync { b.service.entries[id] })
        #expect(e.facts.jobs == 0)
        #expect(e.jobsUnreadSince == nil)
        #expect(Admission(b.service) == .ready)
      }
    }
  }

  @Test(arguments: [Listed.noList, .nothing, .shell])
  func aStopOnThisMacCountsTheJobsThatRunNow(_ listed: Listed) throws {
    try withShellThatRunsAJob { pid in
      try withMacTurn(claude: pid) { b in
        try stopOnThisMac(b.service, listed)

        let e = try #require(b.service.queue.sync { b.service.entries[id] })
        #expect(e.facts.jobs == 1)
        #expect(e.jobsUnreadSince == nil)
        #expect(Admission(b.service) == .notReady)
      }
    }
  }

  @Test func aRestartOnThisMacWaitsForNoRead() throws {
    try withSleepingChild { child in
      try withMacTurn(claude: Int(child.processIdentifier)) { b in
        try stopOnThisMac(b.service, .noList)

        let restarted = try Service(home: b.home, sbPath: "/usr/bin/true")
        try onLargeStack { try restarted.load() }

        #expect(restarted.queue.sync { restarted.entries[id]?.jobsUnreadSince } == .some(nil))
      }
    }
  }

  @Test func aLivePaneWithoutClaudeOnThisMacEndsNoJobs() throws {
    try withShellThatRunsAJob { pid in
      try withMacTurn(claude: pid) { b in
        try stopOnThisMac(b.service, .shell)
        b.service.queue.sync {
          var s = Service.Snapshot()
          s.taken = nowMs()
          s.readAt = s.taken
          s.panes[b.service.paneName(id, .claude)] = live(100)
          s.processes = Read.shellAlone.processes
          b.service.install(s)
        }

        try b.tick()

        #expect(b.service.queue.sync { b.service.entries[id]?.facts.jobs } == 1)
      }
    }
  }

  /// The snapshot in this test holds no processes.
  @Test func theNextTickOnThisMacCountsFromItsSnapshot() throws {
    try withShellThatRunsAJob { pid in
      try withMacTurn(claude: pid) { b in
        try stopOnThisMac(b.service, .shell)
        try #require(b.service.queue.sync { b.service.entries[id]?.facts.jobs } == 1)

        try b.tick()

        #expect(b.service.queue.sync { b.service.entries[id]?.facts.jobs } == 0)
      }
    }
  }
}
