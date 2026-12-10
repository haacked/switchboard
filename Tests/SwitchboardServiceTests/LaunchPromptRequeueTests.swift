import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A launch's prompt that claude never read goes back to the queue with its own `sent` event, and a retry of a
/// refused resume runs until it starts claude (#648).
@Suite struct LaunchPromptRequeueTests {
  static let prompt = "/go x"

  /// Adds a stopped session and records the `sb send --run-here` of `prompt` that resumed it, as `deliver` and
  /// `startClaude` record it. It returns the `sent` event.
  static func resumedWithRunHere(
    _ service: Service, cwd: String = "/tmp", by: MessageAuthor = .you, from: String? = nil
  ) throws -> Event {
    let s = Session(id: "s1", name: "t", cwd: cwd, branch: nil, claudeSessionId: "c-s1", model: nil, created: 0)
    try service.store.save(s)
    return try service.queue.sync {
      service.entries["s1"] = Service.Entry(session: s)
      let sent = try service.recordSent("s1", prompt, .resumed, by: by, from: from, extra: ["runHere": true])
      service.record("s1", "resumed", ["prompt": .string(prompt), "trigger": .string(LaunchTrigger.send.rawValue)])
      // `startClaude` keeps the id of the `sent` event whose message it launches with.
      service.entries["s1"]?.launchSent = sent.id
      return sent
    }
  }

  /// Records the trust dialog of the launch that `resumedWithRunHere` recorded. The caller runs it on the state queue.
  static func recordTrustDialog(_ service: Service, _ sent: Event, launch: Int64) {
    service.record(
      "s1", "trust_dialog",
      [
        "folder": "/tmp", "prompt": .string(prompt), "sent": .number(Double(sent.id)),
        "launch": .number(Double(launch)),
      ])
  }

  static func pending(_ service: Service) -> [Service.QueuedMessage] {
    service.queue.sync { service.entries["s1"]?.pending ?? [] }
  }

  static func lastLaunch(_ service: Service) throws -> Int64 {
    try #require(service.queue.sync { service.entries["s1"]?.facts.lastLaunch })
  }

  static func expectTheSend(_ message: Service.QueuedMessage?, _ sent: Event) {
    #expect(message?.text == prompt)
    #expect(message?.sent?.id == sent.id)
    #expect(message?.runHere == true)
  }

  // MARK: The send's details

  @Test(arguments: [CodeModeRefusal.managed, .off])
  func aRefusedResumeRequeuesItsPromptWithItsSentEvent(_ cause: CodeModeRefusal) throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)

      service.queue.sync { service.recordCodeModeRefusal("s1", cause, launchedAt: launch) }

      Self.expectTheSend(Self.pending(service).first, sent)
    }
  }

  @Test func aClosedTrustCardRequeuesItsPromptWithItsSentEvent() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let card = try service.queue.sync {
        Self.recordTrustDialog(service, sent, launch: launch)
        return try #require(service.entries["s1"]?.facts.trustCard)
      }

      service.queue.sync { service.closeStartupDialog(card) }

      Self.expectTheSend(Self.pending(service).first, sent)
    }
  }

  /// A pause holds the prompt of a launch whose claude never read it. The held message keeps the send's author,
  /// its sender, and its `runHere`.
  @Test func aPauseHoldsTheLaunchPromptWithTheSendsDetails() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service, by: .claude, from: "m1")

      service.queue.sync { service.holdUnreadLaunchPrompt("s1", service.entries["s1"]!) }

      let held = try #require(Self.pending(service).first)
      #expect(held.text == Self.prompt)
      #expect(held.runHere)
      #expect(held.sent?.data["by"]?.string == "claude")
      #expect(held.sent?.data["from"]?.string == "m1")
      #expect(held.sent?.data["held"]?.bool == true)
      #expect(held.sent?.data["resends"] == .number(Double(sent.id)))
    }
  }

  /// A refusal that sbd reads after a pause held the launch's prompt queues the prompt once.
  @Test func aRefusalAfterAPauseHeldThePromptQueuesItOnce() throws {
    try withService { service, _ in
      _ = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)

      service.queue.sync {
        service.holdUnreadLaunchPrompt("s1", service.entries["s1"]!)
        service.recordCodeModeRefusal("s1", .off, launchedAt: launch)
      }

      #expect(Self.pending(service).map(\.text) == [Self.prompt])
    }
  }

  /// A requeue whose `sent` event the log no longer holds queues the text alone.
  @Test func aPromptWhoseSentEventIsGoneQueuesTheTextAlone() throws {
    try withService { service, _ in
      _ = try Self.resumedWithRunHere(service)

      service.queue.sync { _ = service.requeueLaunchPrompt("s1", Self.prompt, sent: 9_999) }

      let first = try #require(Self.pending(service).first)
      #expect(first.text == Self.prompt)
      #expect(first.sent == nil)
    }
  }

  /// A dead pane that shows the refusal requeues the refused launch's prompt and asks for the retry. The test hands
  /// `noteDeadScreen` the screen, because the service has no fake site that returns one.
  @Test func aDeadScreenThatShowsARefusalRequeuesThePromptAndAsksForTheRetry() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let screen =
        "This session was started in Code Mode (experimental), which is off, so it can't be resumed.\n\n"
        + Service.stoppedPaneMessage + "\n"

      service.queue.sync { service.noteDeadScreen("s1", launch: launch, .success(screen)) }

      #expect(service.queue.sync { service.entries["s1"]?.facts.codeModeRetry } == .send)
      Self.expectTheSend(Self.pending(service).first, sent)
      #expect(service.queue.sync { service.entries["s1"]?.codeModeChecked } == launch)
    }
  }

  // MARK: A send or a start before the tick reads the dead pane

  /// claude exited at the trust dialog, and a send comes before the tick closes the card. The launch's prompt goes
  /// first, ahead of the new message. The live cap of 0 queues the start, so the test launches no claude.
  @Test func aSendAfterAnExitAtTheTrustDialogQueuesTheLaunchPromptFirst() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      try service.queue.sync {
        service.liveCap = 0
        Self.recordTrustDialog(service, sent, launch: launch)
        _ = try service.deliver("s1", "second", by: .you, trigger: .send)
      }

      let pending = Self.pending(service)
      #expect(pending.map(\.text) == [Self.prompt, "second"])
      Self.expectTheSend(pending.first, sent)
      #expect(service.queue.sync { service.entries["s1"]?.facts.trustCard } == nil)
    }
  }

  /// claude exited at the trust dialog of a session that was then paused, and `sb resume -m` comes before the tick
  /// closes the card. The resume message goes ahead of the launch's prompt, as it does after the tick.
  @Test func aResumeAfterAnExitAtTheTrustDialogQueuesTheResumeMessageFirst() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      try service.queue.sync {
        service.liveCap = 0
        Self.recordTrustDialog(service, sent, launch: launch)
        try service.update("s1") { $0.pause = Pause(by: .you, since: 1) }
        try service.unpause("s1", outcome: nil, message: "resume", trigger: .resume, by: .you, from: nil)
      }

      let pending = Self.pending(service)
      #expect(pending.map(\.text) == ["resume", Self.prompt])
      Self.expectTheSend(pending.last, sent)
    }
  }

  /// claude exited at the trust dialog, and a start without a message comes before the tick closes the card. The
  /// launch's prompt goes back to the queue. The live cap of 0 queues the start, so the test launches no claude.
  @Test func aStartAfterAnExitAtTheTrustDialogQueuesTheLaunchPrompt() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      try service.queue.sync {
        service.liveCap = 0
        Self.recordTrustDialog(service, sent, launch: launch)
        try service.launch("s1", prompt: nil, trigger: .send)
      }

      let pending = Self.pending(service)
      #expect(pending.map(\.text) == [Self.prompt])
      Self.expectTheSend(pending.first, sent)
      #expect(service.queue.sync { service.entries["s1"]?.facts.trustCard } == nil)
    }
  }

  // MARK: The retry

  static func entry(
    pending: [String] = [], retry: LaunchTrigger? = nil, started: Bool = false, queued: Bool = false,
    paused: Bool = false
  ) -> Service.Entry {
    var s = Session(id: "s1", name: "t", cwd: "/tmp", branch: nil, claudeSessionId: "c-s1", model: nil, created: 0)
    if paused { s.pause = Pause(by: .you, since: 1) }
    var e = Service.Entry(session: s)
    e.pending = pending.map { Service.QueuedMessage(text: $0, sent: nil) }
    e.facts.lastLaunch = 1_000
    if let retry {
      e.facts.lastResumeTrigger = retry
      e.facts.codeModeRefusedLaunch = 1_000
    }
    if started { e.facts.lastStart = 1_500 }
    e.queuedSince = queued ? 2_000 : nil
    return e
  }

  static func relaunch(_ e: Service.Entry, now: Int64 = 10_000) -> LaunchTrigger? {
    Service.relaunchTrigger(e, now: now)
  }

  /// A refused resume that carried no message launches its retry too.
  @Test func aRetryLaunchesWithoutAMessage() throws {
    #expect(Self.relaunch(Self.entry(retry: .send)) == .send)
  }

  @Test func aRetryLaunchesWithAMessage() throws {
    #expect(Self.relaunch(Self.entry(pending: ["hello"], retry: .resume)) == .resume)
  }

  @Test func aRetryWaitsForAStartThatTheLiveCapQueued() throws {
    #expect(Self.relaunch(Self.entry(retry: .send, queued: true)) == nil)
  }

  @Test func aRetryWaitsForTheResumeOfAPausedSession() throws {
    #expect(Self.relaunch(Self.entry(retry: .send, paused: true)) == nil)
  }

  @Test func aRetryWaitsFiveSecondsAfterTheLastLaunch() throws {
    #expect(Self.relaunch(Self.entry(retry: .send), now: 5_999) == nil)
  }

  @Test func aMessageAfterAStartedClaudeLaunches() throws {
    #expect(Self.relaunch(Self.entry(pending: ["hello"], started: true)) == .pending)
  }

  /// A claude that died before its SessionStart isn't launched again for a message alone.
  @Test func aMessageAfterAClaudeThatNeverStartedWaits() throws {
    #expect(Self.relaunch(Self.entry(pending: ["hello"])) == nil)
  }

  /// A retry that the live cap queued, whose start then fails for a reason other than an unread host, loses its
  /// place in the queue. The fact keeps the retry, so the tick launches it again.
  @Test func aQueuedRetryWhoseStartFailsStaysDue() throws {
    try withService { service, home in
      _ = try Self.resumedWithRunHere(service, cwd: "\(home.path)/gone")
      let launch = try Self.lastLaunch(service)
      service.queue.sync {
        service.record(
          "s1", "code_mode_refused",
          ["cause": "off", "retry": true, "launch": .number(Double(launch)), "prompt": .string(Self.prompt)])
        service.entries["s1"]?.queuedSince = launch
        service.entries["s1"]?.queuedTrigger = .send
      }

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try #require(service.queue.sync { service.entries["s1"] })
      #expect(e.queuedSince == nil)
      #expect(Service.relaunchTrigger(e, now: launch + 5_000) == .send)
    }
  }
}
