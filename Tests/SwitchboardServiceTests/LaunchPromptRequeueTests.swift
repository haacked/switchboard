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

  /// The queue that a restart rebuilds from the log.
  static func replayedPending(_ service: Service) throws -> [WaitingMessage] {
    let log = try service.queue.sync { try service.store.events(session: "s1") }
    let session = try #require(service.queue.sync { service.entries["s1"]?.session })
    return SessionReplay.replaying(log, session: session).pending
  }

  /// Checks that a restart puts the prompt back in the queue with its `sent` event.
  static func expectTheLogNames(_ service: Service, _ sent: Event) throws {
    #expect(try replayedPending(service).map(\.sent) == [sent.id])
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

  /// A requeue whose `sent` event the log no longer holds queues the text alone, and a repeated one adds nothing.
  @Test func aPromptWhoseSentEventIsGoneQueuesTheTextAlone() throws {
    try withService { service, _ in
      _ = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)

      service.queue.sync {
        service.entries["s1"]?.launchSent = Self.missingSent
        for _ in 1...2 { service.recordCodeModeRefusal("s1", .off, launchedAt: launch) }
      }

      let pending = Self.pending(service)
      #expect(pending.map(\.text) == [Self.prompt])
      #expect(pending.first?.sent == nil)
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

  // MARK: Messages with the launch prompt's text

  /// What happens to a launch whose claude never read its prompt.
  enum Step: Sendable {
    case hold, requeue, restart
  }

  /// Every order of one or two put-backs of one launch's prompt, with and without a restart of sbd between them.
  static let putBacks: [[Step]] = [
    [.hold], [.requeue],
    [.hold, .hold], [.hold, .requeue], [.requeue, .hold], [.requeue, .requeue],
    [.hold, .restart, .hold], [.hold, .restart, .requeue], [.requeue, .restart, .hold], [.requeue, .restart, .requeue],
  ]

  /// Runs the steps. A requeue goes through `recordCodeModeRefusal`, which records the event that replay reads.
  static func run(_ steps: [Step], _ service: Service) throws {
    let launch = try lastLaunch(service)
    for step in steps {
      switch step {
      case .hold: service.queue.sync { service.holdUnreadLaunchPrompt("s1", service.entries["s1"]!) }
      case .requeue: service.queue.sync { service.recordCodeModeRefusal("s1", .off, launchedAt: launch) }
      case .restart:
        service.queue.sync { service.entries = [:] }
        try service.load()
      }
    }
  }

  static func addSession(_ service: Service) throws {
    let s = Session(id: "s1", name: "t", cwd: "/tmp", branch: nil, claudeSessionId: "c-s1", model: nil, created: 0)
    try service.store.save(s)
    service.queue.sync { service.entries["s1"] = Service.Entry(session: s) }
  }

  /// Records a launch of the session with `prompt`, as `startClaude` and `noteLaunch` do. A prompt that `launch`
  /// passes, such as a new session's first prompt, has no `sent` event.
  static func recordLaunch(_ service: Service, withSent: Bool) throws {
    try service.queue.sync {
      if withSent {
        _ = try recordResume(service, with: prompt, extra: ["runHere": true, "answers": "summary:9"])
      } else {
        service.record("s1", "resumed", ["prompt": .string(prompt), "sent": .null])
        service.entries["s1"]?.launchSent = nil
      }
    }
  }

  static func launched(_ service: Service, withSent: Bool) throws {
    try addSession(service)
    try recordLaunch(service, withSent: withSent)
  }

  /// Queues a message with the launch prompt's text, as a send does, and returns its `sent` event.
  @discardableResult
  static func queueEqualMessage(_ service: Service, _ extra: [String: JSON] = [:]) throws -> Event {
    try service.queue.sync {
      let sent = try service.recordSent("s1", prompt, .queued, by: .you, from: nil, extra: extra)
      service.entries["s1"]?.pending.append(Service.QueuedMessage(text: prompt, sent: sent))
      return sent
    }
  }

  /// Checks that a restart rebuilds the live queue, in the same order.
  static func expectTheReplayAgrees(_ service: Service) throws {
    let replayed = try replayedPending(service)
    let live = pending(service)
    #expect(replayed.map(\.text) == live.map(\.text))
    #expect(replayed.map(\.sent) == live.map { $0.sent?.id })
  }

  @Test(arguments: putBacks, [true, false])
  func anUnreadLaunchPromptIsQueuedOnce(_ steps: [Step], launchHasSent: Bool) throws {
    try withService { service, _ in
      try Self.launched(service, withSent: launchHasSent)

      try Self.run(steps, service)

      #expect(Self.pending(service).map(\.text) == [Self.prompt])
      try Self.expectTheReplayAgrees(service)
    }
  }

  /// The user can send a message whose text equals the launch's unread prompt. Both reach claude, the prompt first.
  @Test(arguments: putBacks, [true, false])
  func anEqualQueuedMessageStaysBehindTheUnreadLaunchPrompt(_ steps: [Step], launchHasSent: Bool) throws {
    try withService { service, _ in
      try Self.launched(service, withSent: launchHasSent)
      let equal = try Self.queueEqualMessage(service)

      try Self.run(steps, service)

      let pending = Self.pending(service)
      #expect(pending.map(\.text) == [Self.prompt, Self.prompt])
      #expect(pending.first?.sent?.id != equal.id)
      #expect(pending.last?.sent?.id == equal.id)
      try Self.expectTheReplayAgrees(service)
    }
  }

  @Test func aClosedTrustCardRequeuesItsPromptBeforeAnEqualQueuedMessage() throws {
    try withService { service, _ in
      let sent = try Self.resumedWithRunHere(service)
      let launch = try Self.lastLaunch(service)
      let equal = try Self.queueEqualMessage(service)
      let card = try service.queue.sync {
        Self.recordTrustDialog(service, sent, launch: launch)
        return try #require(service.entries["s1"]?.facts.trustCard)
      }

      service.queue.sync { service.closeStartupDialog(card) }

      #expect(Self.pending(service).map { $0.sent?.id } == [sent.id, equal.id])
      try Self.expectTheReplayAgrees(service)
    }
  }

  /// A queued message with the prompt's text that is not the put-back of the launch under test.
  enum SeparateMessage: CaseIterable, Sendable {
    /// `deliver` records `held` for a message to a paused session.
    case heldOnly
    /// `sendResume` records `first` for a resume message.
    case firstOnly
    /// The store refused the message's `sent` event, or a restart could not read its row.
    case withoutASentEvent
    /// The message's event has the id that the launch names, and the store holds no such row.
    case namesTheLaunchsSentWithoutARow
    /// The put-back of an earlier launch's prompt, which still waits when the launch under test starts.
    case earlierHold, earlierHoldWithoutASent, earlierRequeue, earlierRequeueWithoutASent

    /// Whether a replay of the log rebuilds the message.
    var isInTheLog: Bool { self != .withoutASentEvent && self != .namesTheLaunchsSentWithoutARow }
  }

  static let missingSent: Int64 = 9_999

  /// Launches the session with `prompt` and leaves `message` in its queue. An earlier launch's put-back comes before
  /// the launch under test in the log.
  static func launched(_ service: Service, withSent: Bool, beside message: SeparateMessage) throws {
    try addSession(service)
    switch message {
    case .earlierHold, .earlierHoldWithoutASent:
      try recordLaunch(service, withSent: message == .earlierHold)
      try run([.hold], service)
    case .earlierRequeue, .earlierRequeueWithoutASent:
      try recordLaunch(service, withSent: message == .earlierRequeue)
      try run([.requeue], service)
    default: break
    }
    try recordLaunch(service, withSent: withSent)
    switch message {
    case .heldOnly: try queueEqualMessage(service, ["held": true])
    case .firstOnly: try queueEqualMessage(service, ["first": true])
    case .withoutASentEvent:
      service.queue.sync { service.entries["s1"]?.pending.append(Service.QueuedMessage(text: prompt, sent: nil)) }
    case .namesTheLaunchsSentWithoutARow:
      let event = Event(id: missingSent, session: "s1", t: 0, kind: "sent", data: ["text": .string(prompt)])
      service.queue.sync {
        service.entries["s1"]?.launchSent = missingSent
        service.entries["s1"]?.pending.append(Service.QueuedMessage(text: prompt, sent: event))
      }
    default: break
    }
  }

  static let singlePutBacks: [(Step, launchHasSent: Bool)] = [
    (.hold, true), (.hold, false), (.requeue, true), (.requeue, false),
  ]

  /// The queue's contents don't decide whether the launch's prompt goes back.
  @Test(arguments: SeparateMessage.allCases, singlePutBacks)
  func aSeparateEqualMessageDoesNotStandInForTheLaunchPrompt(
    _ message: SeparateMessage, _ putBack: (Step, launchHasSent: Bool)
  ) throws {
    try withService { service, _ in
      try Self.launched(service, withSent: putBack.launchHasSent, beside: message)
      let separate = try #require(Self.pending(service).first)

      try Self.run([putBack.0], service)

      let pending = Self.pending(service)
      #expect(pending.map(\.text) == [Self.prompt, Self.prompt])
      #expect(pending.last?.sent?.id == separate.sent?.id)
      if message == .namesTheLaunchsSentWithoutARow { #expect(pending.first?.sent?.id != Self.missingSent) }
      if message.isInTheLog { try Self.expectTheReplayAgrees(service) }
    }
  }

  /// `paste` takes a message out of the queue before it types it, and a paste that fails puts the message back.
  @Test(arguments: [Step.hold, .requeue], singlePutBacks)
  func aPromptThatIsOutForAPasteIsNotPutBackAgain(_ first: Step, _ second: (Step, launchHasSent: Bool)) throws {
    try withService { service, _ in
      try Self.launched(service, withSent: second.launchHasSent)
      try Self.run([first], service)
      service.queue.sync { _ = service.entries["s1"]?.pending.removeFirst() }

      try Self.run([second.0], service)

      #expect(Self.pending(service).isEmpty)
    }
  }

  /// `restored` queues a message without its `sent` event when the restart can't read the event's row.
  @Test(arguments: [Step.hold, .requeue], singlePutBacks)
  func aPutBackWhoseRowARestartCouldNotReadIsNotRepeated(
    _ first: Step, _ second: (Step, launchHasSent: Bool)
  ) throws {
    try withService { service, _ in
      try Self.launched(service, withSent: second.launchHasSent)
      try Self.run([first, .restart], service)
      service.queue.sync { service.entries["s1"]?.pending[0].sent = nil }

      try Self.run([second.0], service)

      #expect(Self.pending(service).map(\.text) == [Self.prompt])
    }
  }

  /// The log holds the launch at a time after the times of the put-backs that follow it, as when the clock moves back
  /// after the launch.
  @Test(arguments: putBacks, [true, false])
  func aPutBackAfterTheClockMovedBackIsNotRepeated(_ steps: [Step], launchHasSent: Bool) throws {
    try withService { service, _ in
      let s = Session(id: "s1", name: "t", cwd: "/tmp", branch: nil, claudeSessionId: "c-s1", model: nil, created: 0)
      try service.store.save(s)
      let ahead = nowMs() + 600_000
      var launch: [String: JSON] = ["prompt": .string(Self.prompt), "sent": .null]
      if launchHasSent {
        let data: JSON = ["text": .string(Self.prompt), "delivery": "resumed", "by": "you"]
        let sent = try service.store.append(Event(session: "s1", t: ahead, kind: "sent", data: data))
        launch["sent"] = .number(Double(sent.id))
      }
      _ = try service.store.append(Event(session: "s1", t: ahead, kind: "resumed", data: .object(launch)))
      try service.load()

      try Self.run(steps, service)

      #expect(Self.pending(service).map(\.text) == [Self.prompt])
      try Self.expectTheReplayAgrees(service)
    }
  }

  /// What sbd does after it loads a log that lacks an event that the store refused.
  enum Then: Sendable {
    case closeCard, refuse, hold
  }

  struct RefusedWrite: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var log: [(kind: String, t: Int64, data: JSON)]
    var then: [Then]
    var queue: [String]
  }

  static let refusedWrites: [RefusedWrite] = {
    func launch(_ prompt: String) -> (kind: String, t: Int64, data: JSON) {
      ("resumed", 10_000, ["prompt": .string(prompt), "sent": .null])
    }
    func hold(_ prompt: String) -> (kind: String, t: Int64, data: JSON) {
      ("sent", 11_000, ["text": .string(prompt), "delivery": "queued", "by": "you", "held": true, "first": true])
    }
    func delivered(_ prompt: String) -> [(kind: String, t: Int64, data: JSON)] {
      ["pasting", "delivered"].map { ($0, 12_000, ["text": .string(prompt)]) }
    }
    func dialog(_ prompt: JSON, launchedAt launch: Int64) -> (kind: String, t: Int64, data: JSON) {
      ("trust_dialog", 21_000, ["folder": "/tmp", "launch": .number(Double(launch)), "prompt": prompt])
    }
    return [
      RefusedWrite(
        testDescription: "a second launch",
        log: [launch("old"), hold("old")] + delivered("old") + [dialog("new", launchedAt: 20_000)],
        then: [.closeCard], queue: ["new"]),
      RefusedWrite(
        testDescription: "a second launch at the first one's time",
        log: [launch("old"), hold("old")] + delivered("old") + [dialog("new", launchedAt: 10_000)],
        then: [.closeCard], queue: ["new"]),
      RefusedWrite(
        testDescription: "a second launch whose prompt a pause held",
        log: [launch("old"), hold("new"), dialog("new", launchedAt: 20_000)],
        then: [.closeCard], queue: ["new"]),
      RefusedWrite(
        testDescription: "a second launch without a prompt",
        log: [launch("old"), hold("old"), dialog(.null, launchedAt: 20_000)],
        then: [.closeCard, .hold], queue: ["old"]),
      RefusedWrite(
        testDescription: "the answer to an earlier launch's dialog",
        log: [launch("old"), dialog("old", launchedAt: 10_000), launch("new")],
        then: [.closeCard, .refuse], queue: ["new", "old"]),
      RefusedWrite(
        testDescription: "the answer to an earlier launch's dialog, before a pause",
        log: [launch("old"), dialog("old", launchedAt: 10_000), launch("new")],
        then: [.closeCard, .hold], queue: ["new", "old"]),
      RefusedWrite(
        testDescription: "the answer to an earlier launch's dialog, between two pauses",
        log: [launch("old"), dialog("old", launchedAt: 10_000), launch("new"), hold("new")],
        then: [.closeCard, .hold], queue: ["old", "new"]),
    ]
  }()

  /// `record` keeps the effect of an event that the store refused only until a restart.
  @Test(arguments: refusedWrites)
  func aRestartAfterARefusedWriteQueuesEachPromptOnce(_ row: RefusedWrite) throws {
    try withService { service, _ in
      try Self.addSession(service)
      for event in row.log {
        _ = try service.store.append(Event(session: "s1", t: event.t, kind: event.kind, data: event.data))
      }
      try service.load()

      for step in row.then {
        switch step {
        case .closeCard:
          let card = try #require(service.queue.sync { service.entries["s1"]?.facts.startupDialogCard })
          service.queue.sync { service.closeStartupDialog(card) }
        case .refuse: try Self.run([.requeue], service)
        case .hold: try Self.run([.hold], service)
        }
      }

      #expect(Self.pending(service).map(\.text) == row.queue)
      try Self.expectTheReplayAgrees(service)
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
