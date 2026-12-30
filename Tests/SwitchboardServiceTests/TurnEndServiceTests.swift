import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let slackRoot = "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"

private func slackCondition() -> Wait {
  var condition = Wait(id: "wb", kind: .reply, created: 40)
  condition.url = slackRoot
  return condition
}

private func pendingPause(until: Wait? = nil) -> TurnEndAction {
  .pause(Pause(by: .claude, reason: "wait for Alex", since: 5, until: until), requested: 5)
}

extension Service {
  /// Adds the started session `s1` to the service and to the store, with what it asked for at the end of its turn.
  fileprivate func addStarted(_ action: TurnEndAction?) throws {
    var s = makeSession("s1", name: "t")
    s.started = true
    s.atTurnEnd = action.map { Box($0) }
    try store.save(s)
    let session = s
    queue.sync { entries["s1"] = Entry(session: session) }
  }

  fileprivate func entry() throws -> Entry {
    try #require(queue.sync { entries["s1"] })
  }

  fileprivate func apply(at now: Int64) { queue.sync { applyAtTurnEnd("s1", now: now) } }

  fileprivate func kinds() throws -> [String] { try store.events(session: "s1").map(\.kind) }
}

/// When a session's turn has ended, and what a pending pause of its own does then.
@Suite(.timeLimit(.minutes(1))) struct TurnEndServiceTests {
  static let now: Int64 = 100 * 60_000

  private static func event(_ kind: String, _ data: JSON = [:]) -> Event {
    Event(session: "s1", t: now - 5_000, kind: kind, data: data)
  }

  private static let start = event("SessionStart", ["source": "startup"])
  private static let prompt = event("UserPromptSubmit", ["prompt": "Fix it."])
  private static let stop = event("Stop", ["last_assistant_message": "Done."])
  private static let subagent = event("SubagentStart", ["agent_id": "a1", "agent_type": "general-purpose"])
  private static let jobReport = event(
    "UserPromptSubmit", ["prompt": "<task-notification>The job finished.</task-notification>"])

  static let ended: [Named<[Event]>] = [
    Named("no turn yet", [start]),
    Named("a Stop", [start, prompt, stop]),
    Named("an API error", [start, prompt, event("StopFailure", ["error": "rate_limit"])]),
    Named("Escape", [start, prompt, event("idle")]),
    Named("a claude that exited", [start, prompt, event("exited")]),
    Named(
      "a subagent that stopped",
      [start, prompt, subagent, event("SubagentStop", ["agent_id": "a1"]), stop]),
  ]

  static let running: [Named<[Event]>] = [
    Named("a turn", [start, prompt]),
    Named("a tool call, or a lost Stop", [start, prompt, event("PreToolUse", ["tool_name": "Bash"])]),
    Named("a subagent after the Stop", [start, prompt, subagent, stop]),
    Named("the turn that a job's report starts", [start, prompt, stop, jobReport]),
  ]

  private static func entry(_ events: [Event]) -> Service.Entry {
    var e = Service.Entry(session: makeSession("s1", name: "t"))
    for event in events { e.facts.apply(event) }
    return e
  }

  private static func turnEnded(_ e: Service.Entry) throws -> Bool {
    var result = false
    try withService(config: slackPollConfig) { service, _ in
      result = service.queue.sync { service.mainTurnEnded(e, now: now) }
    }
    return result
  }

  // MARK: mainTurnEnded

  @Test(arguments: ended)
  func theTurnHasEndedAfter(_ shape: Named<[Event]>) throws {
    #expect(try Self.turnEnded(Self.entry(shape.value)))
  }

  @Test(arguments: running)
  func theTurnHasNotEndedDuring(_ shape: Named<[Event]>) throws {
    #expect(try !Self.turnEnded(Self.entry(shape.value)))
  }

  /// A subagent that lost its SubagentStop must not keep the pause from applying.
  @Test func aSubagentThatWentQuietStopsCounting() throws {
    var e = Self.entry([Self.start, Self.prompt, Self.subagent, Self.stop])
    e.facts.lastSubagentEvent = Self.now - Attention.subagentQuietMs - 1

    #expect(try Self.turnEnded(e))
  }

  /// A pending pause holds the queue, so a queued message that counted would keep the pause from ever applying.
  @Test func aQueuedMessageDoesNotCount() throws {
    var e = Self.entry([Self.start, Self.prompt, Self.stop])
    e.pending = [Service.QueuedMessage(text: "note", sent: nil)]

    #expect(try Self.turnEnded(e))
  }

  @Test func aBackgroundJobDoesNotCount() throws {
    var e = Self.entry([Self.start, Self.prompt, Self.stop])
    e.facts.jobs = 2

    #expect(try Self.turnEnded(e))
  }

  @Test(arguments: [(Int64(1_000), false), (Service.inFlightMs, true)])
  func aPasteCountsOnlyWhileItIsOnItsWay(_ ago: Int64, _ ended: Bool) throws {
    var e = Self.entry([Self.start, Self.prompt, Self.stop])
    e.inFlight = Service.InFlight(Self.now - ago)

    #expect(try Self.turnEnded(e) == ended)
  }

  /// Claude reads a launch's prompt only after SessionStart, so the prompt counts for longer than a paste does.
  @Test(arguments: [(Int64(30_000), false), (Service.startingMs, true)])
  func aLaunchPromptCountsUntilTheStartIsOverdue(_ ago: Int64, _ ended: Bool) throws {
    var e = Self.entry([])
    e.facts.lastLaunch = Self.now - ago
    e.inFlight = Service.InFlight(Self.now - ago)

    #expect(try Self.turnEnded(e) == ended)
  }

  // MARK: The pause applies

  @Test func thePauseWaitsForTheTurnAndThenAppliesWithMessagesQueued() throws {
    try withService(config: slackPollConfig) { service, _ in
      let until = Wait(id: "wb", kind: .date, until: Self.now + 60_000, created: 40)
      try service.addStarted(pendingPause(until: until))
      service.queue.sync {
        service.entries["s1"]?.pending = [Service.QueuedMessage(text: "note", sent: nil)]
        service.entries["s1"]?.facts.turnRunning = true
      }

      service.apply(at: Self.now)

      #expect(try service.entry().session.pause == nil)
      #expect(try service.entry().session.atTurnEnd?.value == pendingPause(until: until))

      service.queue.sync { service.entries["s1"]?.facts.turnRunning = false }
      service.apply(at: Self.now)

      let e = try service.entry()
      #expect(e.session.atTurnEnd == nil)
      #expect(e.session.pause?.reason == "wait for Alex")
      #expect(e.session.pause?.since == Self.now)
      #expect(e.session.pause?.until == until)
      #expect(e.pending.map(\.text) == ["note"])
      #expect(try service.store.sessions().first?.pause == e.session.pause)
      #expect(try service.store.sessions().first?.atTurnEnd == nil)
      #expect(try service.kinds().filter { $0 == "paused" }.count == 1)
    }
  }

  /// An immediate pause clears the same fields, so neither leaves a start behind that would launch claude.
  @Test func thePauseClearsEveryStartThatWaits() throws {
    try withService(config: slackPollConfig) { service, _ in
      try service.addStarted(pendingPause())
      service.queue.sync {
        service.entries["s1"]?.queuedSince = 1
        service.entries["s1"]?.queuedTrigger = .pending
        service.entries["s1"]?.jumpedAt = 1
        service.entries["s1"]?.mcpRelaunch = .pending
        service.entries["s1"]?.resumeLaunch = .resume
      }

      service.apply(at: Self.now)

      let e = try service.entry()
      #expect(e.session.pause != nil)
      #expect(e.queuedSince == nil)
      #expect(e.queuedTrigger == nil)
      #expect(e.jumpedAt == nil)
      #expect(e.mcpRelaunch == nil)
      #expect(e.resumeLaunch == nil)
    }
  }

  @Test func aSessionThatAskedForNothingIsNotPaused() throws {
    try withService(config: slackPollConfig) { service, _ in
      try service.addStarted(nil)

      service.apply(at: Self.now)

      #expect(try service.entry().session.pause == nil)
      #expect(try service.kinds().isEmpty)
    }
  }

  @Test func aStoreThatRefusesTheSaveStopsNothingAndTheNextTryPauses() throws {
    try withSleepingChild { claude in
      try withService(config: slackPollConfig) { service, home in
        try service.addStarted(pendingPause())
        let pid = Int(claude.processIdentifier)
        service.queue.sync {
          service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
          service.mac.snapshot.claudePids["s1"] = pid
        }
        try home.blockWrites(to: "sessions")

        service.apply(at: Self.now)

        #expect(claude.isRunning)
        #expect(try service.entry().session.pause == nil)
        #expect(try service.entry().session.atTurnEnd?.value == pendingPause())
        #expect(try service.store.sessions().first?.atTurnEnd?.value == pendingPause())
        #expect(try service.kinds().isEmpty)

        try home.unblockWrites(to: "sessions")
        service.apply(at: Self.now)

        #expect(try service.entry().session.pause != nil)
        #expect(try service.entry().session.atTurnEnd == nil)
      }
    }
  }

  // MARK: A session whose turns sbd can't see

  /// Whether the agent runs, whether it sent a hook since its launch, whether sbd marked its hooks missing, and
  /// whether sbd then refuses its request to pause itself. A stopped agent runs no turn.
  static let seen: [(Bool, Bool, Bool, Bool)] = [
    (true, true, false, false), (true, false, false, true), (true, true, true, true), (true, false, true, true),
    (false, true, false, false), (false, false, false, false), (false, false, true, false),
  ]

  @Test(arguments: seen)
  func aSessionWhoseTurnsSbdCanNotSeeIsRefused(runs: Bool, hook: Bool, missing: Bool, refused: Bool) throws {
    try withSleepingChild { claude in
      try withService(config: slackPollConfig) { service, _ in
        try service.addStarted(nil)
        let pid = Int(claude.processIdentifier)
        service.queue.sync {
          if runs {
            service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
            service.mac.snapshot.claudePids["s1"] = pid
          }
          service.entries["s1"]?.facts.hookSinceLaunch = hook
          service.entries["s1"]?.facts.hooksMissing = missing
        }

        var refusal: String?
        do {
          // The answer holds the session's summary, which needs more stack than a test's thread has.
          try onLargeStack {
            try service.queue.sync {
              _ = try service.pauseRequest(["session": "s1", "from": "s1", "by": "claude", "reason": "wait"])
            }
          }
        } catch {
          refusal = "\(error)"
        }

        #expect((refusal != nil) == refused, "\(refusal ?? "accepted")")
        #expect((try service.entry().session.pendingPause == nil) == refused)
        if let refusal, refused { #expect(refusal.contains("no hook"), "\(refusal)") }
      }
    }
  }

  // MARK: What reads the pending pause

  /// A new wait must not reuse the condition's id, and the Slack poll must keep the thread's row. The resolver must
  /// not see the condition, because it would settle it as an ordinary wait.
  @Test func thePendingConditionKeepsItsIdAndItsThreadAndIsNoWait() throws {
    try withService(config: slackPollConfig) { service, _ in
      let until = slackCondition()
      try service.addStarted(pendingPause(until: until))
      let thread = try #require(until.replyThread.flatMap(SlackThreadRef.init(target:)))

      #expect(service.queue.sync { service.waitIds("s1") } == ["wb"])
      for answered in [true, false] {
        #expect(service.queue.sync { service.replyWaitThreads(answered: answered) } == [thread])
      }
      let session = try service.entry().session
      #expect(session.resolvableWaits.isEmpty)
      #expect(session.startHold == nil)
      #expect(Pause.blocker(session) == nil)
      #expect(service.queue.sync { service.pauseCondition("s1", "wb") } == nil)
    }
  }

  @Test func nothingStartsAnotherTurnWhileThePauseWaits() throws {
    try withService(config: slackPollConfig) { service, _ in
      let read = { () throws -> (paste: Bool, notice: Bool, blocker: String?) in
        try service.queue.sync {
          service.entries["s1"]?.facts.live = true
          service.entries["s1"]?.facts.lastStart = Self.now - 60_000
          let e = try #require(service.entries["s1"])
          return (
            service.readyForPaste("s1", now: Self.now), service.canTakeNotice(e, now: Self.now),
            service.pasteBlocker("s1", e, now: Self.now)
          )
        }
      }
      try service.addStarted(nil)
      let free = try read()
      try #require(free.paste)
      try #require(free.notice)

      try service.addStarted(pendingPause())
      let held = try read()

      #expect(!held.paste)
      #expect(!held.notice)
      #expect(held.blocker != nil)
      #expect(held.blocker != free.blocker)
    }
  }

  /// A live cap of 0 queues a start instead of running it, so a message that isn't held shows in `queuedSince`.
  @Test func aMessageToAStoppedClaudeIsHeldAndQueuesNoStart() throws {
    try withService(config: slackPollConfig) { service, _ in
      try service.addStarted(pendingPause())

      let delivery = try service.queue.sync {
        service.liveCap = 0
        return try service.deliver("s1", "note", by: .you, trigger: .send).delivery
      }

      #expect(delivery == .queued)
      let e = try service.entry()
      #expect(e.pending.map(\.text) == ["note"])
      #expect(e.queuedSince == nil)
      #expect(try service.store.events(session: "s1", kinds: ["sent"]).last?.data["held"] == true)
    }
  }

  /// The restore's end starts claude, which the pending pause holds back.
  @Test(arguments: [false, true])
  func aMessageToAReclaimedSessionStartsItsRestoreOnlyWithoutAPendingPause(pending: Bool) throws {
    try withService(config: slackPollConfig) { service, _ in
      try service.addStarted(pending ? pendingPause() : nil)
      let reclaimed = Reclaim(state: .reclaimed, at: 1, repository: "acme/widgets", paths: ["node_modules/"])
      service.queue.sync { service.entries["s1"]?.session.reclaim = Box(reclaimed) }

      let delivery = try service.queue.sync { try service.deliver("s1", "note", by: .you, trigger: .send).delivery }

      #expect(delivery == .queued)
      #expect(try service.entry().pending.map(\.text) == ["note"])
      #expect((try service.entry().session.reclaim?.value == reclaimed) == pending)
    }
  }

  /// What ends the pending pause of a reclaimed session that holds a message.
  enum PendingPauseEnd: String, CaseIterable, Sendable { case resume, removal }

  /// The pending pause kept the message from starting the restore, and the tick launches nothing for a reclaimed
  /// session. So the end of the pause has to start the restore.
  @Test(arguments: PendingPauseEnd.allCases)
  func theEndOfAPendingPauseStartsTheRestoreThatItsHeldMessageWaitsFor(_ end: PendingPauseEnd) throws {
    try withService(config: slackPollConfig) { service, _ in
      try service.addStarted(pendingPause())
      let reclaimed = Reclaim(state: .reclaimed, at: 1, repository: "acme/widgets", paths: ["node_modules/"])
      service.queue.sync { service.entries["s1"]?.session.reclaim = Box(reclaimed) }
      _ = try service.queue.sync { try service.deliver("s1", "note", by: .sbd, trigger: .send) }
      #expect(try service.entry().session.reclaim?.value == reclaimed)

      // The answer holds the session's summary, which needs more stack than a test's thread has.
      try onLargeStack {
        try service.queue.sync {
          switch end {
          case .resume: _ = try service.resumeRequest(["session": "s1"], origin: .mac, gone: nil)
          case .removal:
            try service.setAtTurnEnd(
              "s1", .removal(.init(branch: false, remoteBranch: false, prompts: 0), requested: 6))
          }
        }
      }

      #expect(try service.entry().session.pendingPause == nil)
      #expect(try service.entry().pending.map(\.text) == ["note"])
      #expect(try service.entry().session.reclaim?.value != reclaimed)
    }
  }

  // MARK: Starts and restores

  /// A way to start claude, or to bring a reclaimed session's files back for a start.
  enum StartSite: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case startClaude
    case launchAtTheLiveCap
    case open
    case restoreRequest
    case restoreAtLoad
    case queuedRestore
  }

  /// Every start passes `requireStartable`, and every restore passes `beginRestore` or `startRestore`. None of them
  /// may get ahead of the pause, queue a start, or stop another session for a start that never runs.
  @Test(arguments: StartSite.allCases)
  func nothingStartsOrRestoresASessionThatPausesWhenItsTurnEnds(_ site: StartSite) throws {
    try withService(config: ["claude": "/usr/bin/false", "tmux": "/usr/bin/true"]) { service, _ in
      try service.addStarted(pendingPause())
      let reclaimed = Reclaim(state: .reclaimed, at: 1, repository: "acme/widgets", paths: ["node_modules/"])
      let restores = [.restoreRequest, .restoreAtLoad, .queuedRestore].contains(site)
      service.queue.sync {
        service.liveCap = 0
        if restores {
          service.entries["s1"]?.session.reclaim = Box(reclaimed)
          service.entries["s1"]?.pending = [Service.QueuedMessage(text: "note", sent: nil)]
        }
      }

      var refusal: String?
      do {
        try onLargeStack {
          try service.queue.sync {
            switch site {
            case .startClaude: try service.startClaude("s1", prompt: nil, trigger: .pending)
            case .launchAtTheLiveCap: try service.launch("s1", prompt: "note", trigger: .send)
            case .open: try service.openSession("s1")
            case .restoreRequest: _ = try service.restoreRequest(["session": "s1"])
            case .restoreAtLoad: service.recoverReclaims()
            case .queuedRestore:
              var restoring = reclaimed
              restoring.state = .restoring
              service.entries["s1"]?.session.reclaim = Box(restoring)
              service.restoreQueue = ["s1"]
              service.startQueuedRestores()
            }
          }
        }
      } catch { refusal = "\(error)" }

      let refuses = [.startClaude, .launchAtTheLiveCap, .restoreRequest].contains(site)
      #expect((refusal != nil) == refuses, "\(refusal ?? "no refusal")")
      if let refusal { #expect(refusal.contains("pauses itself when its turn ends"), "\(refusal)") }
      let e = try service.entry()
      #expect(e.session.pendingPause != nil)
      #expect(e.queuedSince == nil)
      #expect(e.jumpedAt == nil)
      #expect(e.pending.map(\.text) == (restores ? ["note"] : []))
      #expect(e.session.reclaim?.value == (restores ? reclaimed : nil))
      #expect(service.queue.sync { service.restoresInFlight.isEmpty })
      let started: Set = ["started", "resumed", "start-queued", "restoring", "stopped"]
      #expect(try service.kinds().allSatisfy { !started.contains($0) })
    }
  }

  /// `sb attach` and the app read the terminals of a stopped session. The Claude pane then shows why claude doesn't
  /// start, as it does for a paused session.
  @Test func showingASessionThatPausesWhenItsTurnEndsStartsNoAgent() throws {
    try withService(config: ["claude": "/usr/bin/false", "tmux": "/usr/bin/true"]) { service, _ in
      try service.addStarted(pendingPause())

      let answer = service.handleOnLargeStack(Request(op: "terminals", args: ["session": "s1"]))

      #expect(answer.error == nil)
      let e = try service.entry()
      #expect(e.session.pendingPause != nil)
      let started: Set = ["started", "resumed", "start-queued"]
      #expect(try service.kinds().allSatisfy { !started.contains($0) })
    }
  }

  /// The pause cleared the start that the live cap had queued, so the resume has to start claude itself.
  @Test(arguments: [nil, "Go on."])
  func aResumeThatCancelsThePauseStartsAStoppedAgent(_ message: String?) throws {
    try withService(config: ["claude": "/usr/bin/false", "tmux": "/usr/bin/true"]) { service, _ in
      try service.addStarted(pendingPause())
      var args: [String: JSON] = ["session": "s1"]
      if let message { args["message"] = .string(message) }

      let answer = service.handleOnLargeStack(Request(op: "resume", args: .object(args)))

      #expect(answer.error == nil)
      let e = try service.entry()
      #expect(e.session.pendingPause == nil)
      let kinds = try service.kinds()
      #expect(kinds.contains("started") || kinds.contains("resumed"), "\(kinds)")
    }
  }

  /// The live cap queued the start before the session asked for the pause.
  @Test func aRequestToPauseClearsAStartThatTheLiveCapQueued() throws {
    try withService(config: slackPollConfig) { service, _ in
      try service.addStarted(nil)
      try service.queue.sync {
        service.entries["s1"]?.queuedSince = 1
        service.entries["s1"]?.queuedTrigger = .pending
        service.entries["s1"]?.jumpedAt = 1
        try service.setAtTurnEnd("s1", pendingPause())
      }

      let e = try service.entry()
      #expect(e.session.pendingPause != nil)
      #expect(e.queuedSince == nil)
      #expect(e.queuedTrigger == nil)
      #expect(e.jumpedAt == nil)
    }
  }

  /// The pause, the messages that wait, a resume that waits, and the launch that the tick then starts.
  static let relaunches: [Named<(TurnEndAction?, Bool, LaunchTrigger?, LaunchTrigger?)>] = [
    Named("a message for a stopped claude", (nil, true, nil, .pending)),
    Named("a resume for a stopped claude", (nil, true, .resume, .resume)),
    Named("nothing waits", (nil, false, nil, nil)),
    Named("a message that a pending pause holds", (pendingPause(), true, nil, nil)),
    Named("a resume that a pending pause holds", (pendingPause(), true, .resume, nil)),
  ]

  @Test(arguments: relaunches)
  func theTickLaunchesNothingForAMessageThatAPendingPauseHolds(
    _ row: Named<(TurnEndAction?, Bool, LaunchTrigger?, LaunchTrigger?)>
  ) {
    let (action, waits, resume, launch) = row.value
    var e = Self.entry([Self.start, Self.prompt, Self.stop, Self.event("exited")])
    e.session.atTurnEnd = action.map { Box($0) }
    if waits { e.pending = [Service.QueuedMessage(text: "note", sent: nil)] }
    e.resumeLaunch = resume

    #expect(Service.relaunchTrigger(e, now: Self.now) == launch)
  }

  /// The session set the pause on this Mac, so a host can't end it.
  @Test func aHostCanNotCancelThePendingPause() throws {
    try withService(config: slackPollConfig) { service, _ in
      try service.addStarted(pendingPause())

      let error = #expect(throws: APIError.self) {
        try service.queue.sync {
          _ = try service.resumeRequest(["session": "s1"], origin: .remote(.host("mini")), gone: nil)
        }
      }

      #expect(error?.description.contains("can't resume it") == true, "\(String(describing: error))")
      #expect(try service.entry().session.atTurnEnd?.value == pendingPause())
    }
  }

  /// The pause was made on this Mac, so a host can't end it.
  @Test func aHostCanNotEndAPause() throws {
    try withService(config: slackPollConfig) { service, _ in
      try service.addStarted(nil)
      let pause = Pause(by: .you, since: 5)
      service.queue.sync {
        service.entries["s1"]?.session.host = "mini"
        service.entries["s1"]?.session.pause = pause
      }

      let error = #expect(throws: APIError.self) {
        try service.queue.sync {
          _ = try service.resumeRequest(["session": "s1"], origin: .remote(.host("mini")), gone: nil)
        }
      }

      #expect(
        error?.description.contains("is paused, and mini can't resume it") == true, "\(String(describing: error))")
      #expect(try service.entry().session.pause == pause)
    }
  }

  // MARK: Load

  @Test func loadClearsAnActionThatItCanNotReadAndKeepsAPause() throws {
    try withService(config: slackPollConfig) { service, _ in
      var fields = try #require(try JSON(encoding: makeSession("s1", name: "t")).object)
      let pause: JSON = ["by": "claude", "since": 42]
      let removal: JSON = ["branch": false, "remoteBranch": false, "prompts": 1]
      let unreadable: [JSON] = [
        "later", [:], ["requested": 5, "pause": ["by": "martian", "since": 1]],
        ["requested": 5, "pause": pause, "removal": removal],
      ]
      for slot in unreadable {
        fields["atTurnEnd"] = slot
        let session = try JSONCoding.convert(JSON.object(fields), to: Session.self)

        let loaded = try service.queue.sync { try service.upgraded(session) }

        #expect(loaded.atTurnEnd == nil, "\(slot.text)")
        #expect(try service.store.sessions().first?.atTurnEnd == nil, "\(slot.text)")
      }
      var good = makeSession("s1", name: "t")
      good.atTurnEnd = Box(pendingPause())
      let session = good

      #expect(try service.queue.sync { try service.upgraded(session) }.atTurnEnd?.value == pendingPause())
    }
  }
}
