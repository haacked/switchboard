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
      return try recordResume(
        service, with: prompt, by: by, from: from, extra: ["runHere": true, "answers": "summary:9"])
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

  static let accountLogin = "user@example.com"
  static let accountItems = ["Exit Claude Code", "Change login", "Copy to \(accountLogin) and continue"]

  /// Records the account dialog of the launch that `resumedWithRunHere` recorded, with the D3 data, and returns its
  /// card. The caller runs it on the state queue.
  static func recordAccountDialog(
    _ service: Service, _ sent: Event, launch: Int64, items: [String] = Self.accountItems
  ) throws -> Card {
    service.record(
      "s1", "account_dialog",
      [
        "startedAs": "another account", "loggedInAs": .string(accountLogin), "items": .array(items.map(JSON.string)),
        "from": "/accounts/.claude-work", "to": "/accounts/.claude-max", "prompt": .string(prompt),
        "sent": .number(Double(sent.id)), "launch": .number(Double(launch)),
      ])
    return try #require(service.entries["s1"]?.facts.cards.first { $0.kind == .account })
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

  /// Checks that a restart puts the prompt back in the queue with its `sent` event.
  static func expectTheLogNames(_ service: Service, _ sent: Event) throws {
    let log = try service.queue.sync { try service.store.events(session: "s1") }
    let session = try #require(service.queue.sync { service.entries["s1"]?.session })
    #expect(SessionReplay.replaying(log, session: session).pending.map(\.sent) == [sent.id])
  }

  // MARK: The send's details

  @Test(arguments: [CodeModeRefusal.managed, .off])
  func aRefusedResumeRequeuesItsPromptWithItsSentEvent(_ cause: CodeModeRefusal) throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)

      service.queue.sync { service.recordCodeModeRefusal("s1", cause, launchedAt: launch) }

      Self.expectTheSend(Self.pending(service).first, sent)
      try Self.expectTheLogNames(service, sent)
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
      try Self.expectTheLogNames(service, sent)
    }
  }

  /// Exit, a stop, or a crash at the account dialog puts the launch's prompt back with its own `sent` event.
  @Test func aClosedAccountCardRequeuesItsPromptWithItsSentEvent() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let card = try service.queue.sync { try Self.recordAccountDialog(service, sent, launch: launch) }

      service.queue.sync { service.closeStartupDialog(card) }

      Self.expectTheSend(Self.pending(service).first, sent)
      try Self.expectTheLogNames(service, sent)
    }
  }

  /// Replay rebuilds the queue from `account_closed`'s prompt, so the live close must record it.
  @Test func aClosedAccountCardRecordsTheRequeuedPrompt() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let card = try service.queue.sync { try Self.recordAccountDialog(service, sent, launch: launch) }

      service.queue.sync { service.closeStartupDialog(card) }

      let closed = try service.queue.sync { try service.store.events(session: "s1") }.filter {
        $0.kind == "account_closed"
      }
      #expect(closed.map { $0.data["card"]?.int } == [Int(card.id)])
      #expect(closed.first?.data["prompt"]?.string == Self.prompt)
      #expect(closed.first?.data["left"]?.bool != true)
    }
  }

  @Test func aClosedAccountCardLeavesNoCard() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let card = try service.queue.sync { try Self.recordAccountDialog(service, sent, launch: launch) }

      service.queue.sync { service.closeStartupDialog(card) }

      #expect(service.queue.sync { service.entries["s1"]?.facts.cards } == [])
    }
  }

  /// claude reports SessionStart before it draws the account dialog, which it does not do at the trust dialog. Exit
  /// keeps the launch's prompt for the next start, so the tick must not start claude again for the kept prompt,
  /// which would draw the dialog again.
  @Test func anExitAtTheAccountDialogDoesNotRelaunchForTheKeptPrompt() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let card = try service.queue.sync { () throws -> Card in
        service.record("s1", "SessionStart", ["source": "resume"])
        return try Self.recordAccountDialog(service, sent, launch: launch)
      }
      service.queue.sync {
        service.closeStartupDialog(card)
        service.record("s1", "exited", [:])
      }

      let entry = try #require(service.queue.sync { service.entries["s1"] })

      try #require(entry.pending.map(\.text) == [Self.prompt])
      #expect(Service.relaunchTrigger(entry, now: launch + 60_000) == nil)
    }
  }

  /// A message that arrives while claude still exits is new, so the tick starts claude for the queue once claude
  /// is gone.
  @Test func aSendAfterTheExitAtTheAccountDialogRelaunches() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let card = try service.queue.sync { () throws -> Card in
        service.record("s1", "SessionStart", ["source": "resume"])
        return try Self.recordAccountDialog(service, sent, launch: launch)
      }
      try service.queue.sync {
        service.closeStartupDialog(card)
        let next = try service.recordSent("s1", "next", .queued, by: .you, from: nil)
        service.entries["s1"]?.pending.append(Service.QueuedMessage(text: "next", sent: next))
        service.record("s1", "exited", [:])
      }

      let entry = try #require(service.queue.sync { service.entries["s1"] })

      try #require(entry.pending.map(\.text) == [Self.prompt, "next"])
      #expect(Service.relaunchTrigger(entry, now: launch + 60_000) == .pending)
    }
  }

  /// A paste ends with Enter, which picks the account dialog's highlighted item.
  @Test func anOpenAccountCardHoldsAPaste() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let ready = try service.queue.sync { () throws -> [Bool] in
        service.record("s1", "SessionStart", ["source": "resume"])
        let before = service.readyForPaste("s1", now: launch + 60_000)
        _ = try Self.recordAccountDialog(service, sent, launch: launch)
        return [before, service.readyForPaste("s1", now: launch + 60_000)]
      }

      #expect(ready == [true, false])
    }
  }

  /// A pause holds the prompt of a launch whose claude never read it. The held message keeps the send's author,
  /// its sender, its `runHere`, and the card that it answers.
  @Test func aPauseHoldsTheLaunchPromptWithTheSendsDetails() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service, by: .claude, from: "m1")

      service.queue.sync { service.holdUnreadLaunchPrompt("s1", service.entries["s1"]!) }

      let held = try #require(Self.pending(service).first)
      #expect(held.text == Self.prompt)
      #expect(held.runHere)
      #expect(held.sent?.data["by"]?.string == "claude")
      #expect(held.sent?.data["from"]?.string == "m1")
      #expect(held.sent?.data["answers"]?.string == "summary:9")
      #expect(held.sent?.data["held"]?.bool == true)
      #expect(held.sent?.data["resends"] == .number(Double(sent.id)))
    }
  }

  /// sbd can't tell whether a claude at a startup screen that it can't read took the launch's prompt (#954). Each
  /// row holds the `known` of the `startup_screen` events before the pause.
  @Test(arguments: [([Bool](), true), ([false], false), ([false, true], true)])
  func aPauseHoldsTheLaunchPromptUnlessSbdCannotReadTheStartupScreen(_ screens: [Bool], held: Bool) throws {
    try withService { service, _ in
      _ = try Self.resumedWithRunHere(service)

      service.queue.sync {
        for known in screens { service.record("s1", SessionFacts.startupScreenEvent, ["known": .bool(known)]) }
        service.holdUnreadLaunchPrompt("s1", service.entries["s1"]!)
      }

      #expect(Self.pending(service).map(\.text) == (held ? [Self.prompt] : []))
    }
  }

  /// The launch event names the prompt's `sent` event, so a restarted sbd still finds it.
  @Test func aPauseAfterARestartHoldsTheLaunchPromptWithTheSendsDetails() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      service.queue.sync { service.entries = [:] }
      try service.load()

      service.queue.sync { service.holdUnreadLaunchPrompt("s1", service.entries["s1"]!) }

      let held = try #require(Self.pending(service).first)
      #expect(held.runHere)
      #expect(held.sent?.data["answers"]?.string == "summary:9")
      #expect(held.sent?.data["resends"] == .number(Double(sent.id)))
    }
  }

  /// Claude reports SessionStart before it shows the account dialog, so its prompt can be unread after a hook.
  @Test(arguments: [false, true])
  func aRestartKeepsTheSendOfTheLastLaunchsPrompt(afterSessionStart: Bool) throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      service.queue.sync {
        if afterSessionStart { service.record("s1", "SessionStart", ["source": "resume"]) }
        service.entries = [:]
      }
      try service.load()

      #expect(service.queue.sync { service.entries["s1"]?.launchSent } == sent.id)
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

  // MARK: Answers to an account card

  /// The answer's arguments, as the user's `sb allow` or `sb deny` sends them.
  static func answerArgs(_ card: Card, _ behavior: String, _ extra: [String: JSON] = [:]) -> JSON {
    var args: [String: JSON] = [
      "session": "s1", "card": .number(Double(card.id)), "behavior": .string(behavior), "by": "you",
    ]
    for (key, value) in extra { args[key] = value }
    return .object(args)
  }

  /// The refusal of the answer, or nil when it succeeded.
  static func refusal(_ service: Service, _ args: JSON) -> String? {
    service.queue.sync {
      do {
        _ = try service.answer(args, origin: .mac, caller: .inProcess)
        return nil
      } catch {
        return "\(error)"
      }
    }
  }

  /// An account card on a session whose claude runs in no pane, so any typing throws that the terminal doesn't
  /// show the dialog. A refusal that comes before the typing gives its own text.
  static func accountCardWithoutAPane(_ service: Service, items: [String] = Self.accountItems) throws -> Card {
    let sent = try resumedWithRunHere(service)
    let launch = try lastLaunch(service)
    return try service.queue.sync { try recordAccountDialog(service, sent, launch: launch, items: items) }
  }

  static func answered(_ service: Service) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: "s1") }.filter { $0.kind == "answered" }
  }

  static let otherAnswers: [(String, [String: JSON])] = [
    ("allow", ["message": "use work"]), ("deny", ["message": "not now"]), ("allow", ["answers": ["Copy"]]),
    ("deny", ["answers": ["Exit"]]),
  ]

  /// Neither a message nor answers has a place in the account dialog.
  @Test(arguments: otherAnswers)
  func anAccountCardRefusesAMessageOrAnswersBeforeTyping(_ answer: (String, [String: JSON])) throws {
    try withService { service, _ in
      let card = try Self.accountCardWithoutAPane(service)

      let refusal = Self.refusal(service, Self.answerArgs(card, answer.0, answer.1))

      #expect(refusal?.contains("card \(card.id) asks which account continues the session") == true)
    }
  }

  @Test(arguments: otherAnswers)
  func aRefusedAnswerLeavesTheCardOpenAndRecordsNoAnswer(_ answer: (String, [String: JSON])) throws {
    try withService { service, _ in
      let card = try Self.accountCardWithoutAPane(service)

      _ = Self.refusal(service, Self.answerArgs(card, answer.0, answer.1))

      #expect(try Self.answered(service).isEmpty)
      #expect(service.queue.sync { service.entries["s1"]?.facts.cards.map(\.id) } == [card.id])
    }
  }

  /// sbd picks nothing in a menu that is not exactly the one it reads, so neither answer reaches the typing.
  @Test(arguments: [
    [], ["Exit Claude Code", "Change login"],
    ["Exit Claude Code", "Change login", "Copy to other@example.com and continue"],
    ["Exit Claude Code", "Change login", "Continue, and don't ask again for \(accountLogin)"],
    ["Exit Claude Code", "Change login", "Copy to \(accountLogin) and", "continue"],
  ])
  func anAnswerOnAnotherMenuIsRefusedBeforeTyping(_ items: [String]) throws {
    try withService { service, _ in
      let card = try Self.accountCardWithoutAPane(service, items: items)

      let allow = Self.refusal(service, Self.answerArgs(card, "allow"))
      let deny = Self.refusal(service, Self.answerArgs(card, "deny"))

      #expect(allow?.contains("card \(card.id)'s dialog offers no Copy") == true)
      #expect(deny?.contains("card \(card.id)'s dialog offers no Exit") == true)
      #expect(try Self.answered(service).isEmpty)
      #expect(service.queue.sync { service.entries["s1"]?.facts.cards.map(\.id) } == [card.id])
    }
  }

  /// The control for the refusals above: a plain allow or deny reaches the typing, which throws because no pane
  /// shows the dialog. Nothing is answered.
  @Test(arguments: ["allow", "deny"])
  func aPlainAnswerWithoutAPaneFailsAtTheTyping(_ behavior: String) throws {
    try withService { service, _ in
      let card = try Self.accountCardWithoutAPane(service)

      let refusal = Self.refusal(service, Self.answerArgs(card, behavior))

      #expect(refusal == "the terminal doesn't show card \(card.id)'s dialog. Answer it in the terminal")
      #expect(try Self.answered(service).isEmpty)
      #expect(service.queue.sync { service.entries["s1"]?.facts.cards.map(\.id) } == [card.id])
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

  /// A claude that died before its SessionStart isn't launched again until `noteEarlyExit` counts the exit.
  @Test func aMessageAfterAClaudeThatNeverStartedWaits() throws {
    #expect(Self.relaunch(Self.entry(pending: ["hello"])) == nil)
  }

  /// A retry that the live cap queued, whose start then fails for a reason other than an unread host, loses its
  /// place in the queue. The fact keeps the retry, so the tick launches it again after the delay of a failed start.
  @Test func aQueuedRetryWhoseStartFailsStaysDue() throws {
    try withService { service, home in
      _ = try Self.resumedWithRunHere(service, cwd: "\(home.path)/gone")
      let launch = try Self.lastLaunch(service)
      service.queue.sync {
        service.recordCodeModeRefusal("s1", .off, launchedAt: launch)
        service.entries["s1"]?.queuedSince = launch
        service.entries["s1"]?.queuedTrigger = .send
      }

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try #require(service.queue.sync { service.entries["s1"] })
      #expect(e.queuedSince == nil)
      #expect(e.pending.map(\.text) == [Self.prompt])
      let failure = try #require(e.relaunchFailure)
      #expect(Service.relaunchTrigger(e, now: failure.at + failure.delayMs - 1) == nil)
      #expect(Service.relaunchTrigger(e, now: failure.at + failure.delayMs) == .send)
    }
  }
}
