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
    case noJob, oneJob, claudeGone

    var processes: ProcessTable {
      self == .oneJob
        ? BackgroundJobCountTests.table([(400, claude, 400, BackgroundJobCountTests.untilLoop)])
        : BackgroundJobCountTests.table([])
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
          s.panes[service.paneName(id, .claude)] = live(100)
          s.claudePids[id] = claude
        }
        service.install(s, onSite: mini)
      }
    }

    /// Applies a hook that the host's shim sent.
    func hook(_ kind: String, _ fields: [String: JSON] = [:]) throws {
      let digits = String(nowMs() * 1_000_000)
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

    func sendStop(_ listed: Listed) throws {
      var fields: [String: JSON] = ["last_assistant_message": "Done."]
      fields["background_tasks"] = listed.tasks
      try hook("Stop", fields)
    }

    func tick() throws { try service.tickKeepingPanes() }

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

  private static func hostSession(_ id: String) -> Session {
    var s = Session(id: id, name: id, cwd: "/srv/repo", claudeSessionId: "u-\(id)", created: 5)
    s.host = "mini"
    s.started = true
    return s
  }

  /// Starts a turn of the session, whose open PR is ready to merge.
  private static func startTurn(_ service: Service) throws {
    let pr = try JSON(encoding: readyPR())
    service.queue.sync {
      service.record(id, "SessionStart", ["source": "startup"])
      service.record(id, "UserPromptSubmit", ["prompt": "Fix it."])
      service.record(id, "pr", ["pr": pr, "comments": []])
    }
  }

  private func withHostTurn(_ body: (Bench) throws -> Void) throws {
    // No gh, so a merge that a broken guard admits reaches no network.
    let noGitHub: [String: JSON] = ["github": ["gh": "/usr/bin/false", "url": "http://127.0.0.1:9", "pollSeconds": 0]]
    try withReadyService(host: ["liveCap": 1], config: noGitHub) { _, service, facts in
      let s = Self.hostSession(id)
      try service.queue.sync {
        try service.addEntry(s)
        service.siteStates[mini, default: SiteState()].reconciledOn = facts.epoch
        // The tick starts no read of its own while one runs, so only `read` changes the snapshot.
        service.siteStates[mini]?.reading = true
      }
      try Self.startTurn(service)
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

      #expect(b.jobs == 0)
      #expect(b.unreadSince == nil)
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
