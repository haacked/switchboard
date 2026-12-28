import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A message whose start of claude fails waits in the queue when nothing sends it again. A caller that sends it again,
/// or whose sender gets the error, queues nothing, so claude never gets the message twice (#1064).
@Suite(.timeLimit(.minutes(1))) struct FailedStartMessageTests {
  static let mergeText = "PR #7 merged; finish the post-merge steps"

  enum Failure: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case folderGone = "the folder is gone"
    case tmux = "tmux fails"

    var error: String { self == .folderGone ? "is gone" : "tmux new-session" }
  }

  /// Runs `body` with a service whose session s1 is stopped. The last claude never reported its SessionStart. While
  /// `<home>/down` exists, each tmux call fails.
  private func withStopped(
    _ failure: Failure, kind: SessionKind = .work, held: Bool = false, _ change: (inout Session) -> Void = { _ in },
    _ body: (Service, Home) throws -> Void
  ) throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let account = "\(home.path)/account"
    var s = session("s1", kind)
    s.cwd = "\(home.path)/work"
    s.started = true
    s.claudeConfigDir = account
    for folder in [account] + (failure == .folderGone ? [] : [s.cwd]) {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    try "{}".write(toFile: "\(account)/.claude.json", atomically: true, encoding: .utf8)
    try writeStub("\(home.path)/tmux", "[ ! -e '\(home.path)/down' ] || { echo down >&2; exit 1; }")
    if failure == .tmux { try "".write(toFile: "\(home.path)/down", atomically: true, encoding: .utf8) }
    change(&s)
    let service = try makeService(
      home: home,
      config: ["tmux": .string("\(home.path)/tmux"), "codexHomes": [], "github": ["gh": "/usr/bin/true"]])
    try service.queue.sync {
      try service.addEntry(s)
      service.entries["s1"]?.facts.lastLaunch = 1
      if held { try service.queueMessage("s1", "held", by: .you) }
    }
    try body(service, home)
  }

  private func entry(_ service: Service) throws -> Service.Entry {
    try #require(service.queue.sync { service.entries["s1"] })
  }

  private func events(_ service: Service, _ kinds: [String]) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: "s1", kinds: kinds) }
  }

  /// Checks that `texts` wait in this order, also after a restart replays the log.
  private func expectWaiting(
    _ service: Service, _ texts: [String], sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let e = try entry(service)
    let log = try service.queue.sync { try service.store.events(session: "s1") }
    #expect(e.pending.map(\.text) == texts, sourceLocation: sourceLocation)
    #expect(
      SessionReplay.replaying(log, session: e.session).pending.map(\.text) == texts, sourceLocation: sourceLocation)
  }

  private static let dueWait = Wait(id: "w1", kind: .date, until: 1, created: 0)

  /// Checks that the tick waits after the failure, then starts claude once for the messages that wait.
  private func expectRetried(
    _ service: Service, _ home: Home, _ failure: Failure, _ trigger: LaunchTrigger, _ texts: [String]
  ) throws {
    #expect(Service.relaunchTrigger(try entry(service), now: nowMs()) == nil)
    switch failure {
    case .folderGone:
      try FileManager.default.createDirectory(atPath: "\(home.path)/work", withIntermediateDirectories: true)
    case .tmux: try FileManager.default.removeItem(atPath: "\(home.path)/down")
    }
    try onQueue(service) {
      service.relaunchIfDue("s1", now: nowMs() + Service.relaunchRetryMs)
      service.relaunchIfDue("s1", now: nowMs() + 2 * Service.relaunchRetryMs)
    }
    #expect(try events(service, ["started", "resumed"]).map { $0.data["trigger"]?.string } == [trigger.rawValue])
    try expectWaiting(service, texts)
  }

  // MARK: Nothing sends it again

  /// The PR is merged, so the merge can't run again for its message.
  @Test(arguments: Failure.allCases, [false, true])
  func aMergeKeepsItsMessageAndSucceeds(_ failure: Failure, held: Bool) throws {
    try withStopped(failure, held: held) { service, home in
      let attempt = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }

      #expect(attempt.result == .merged)
      let texts = (held ? ["held"] : []) + [Self.mergeText]
      try expectWaiting(service, texts)
      let sent = try events(service, ["sent"]).filter { $0.data["text"]?.string == Self.mergeText }
      #expect(sent.count == 1)
      let kept = try #require(try entry(service).pending.last?.sent)
      #expect(kept.data["by"]?.string == MessageAuthor.sbd.rawValue)
      try expectRetried(service, home, failure, .merge, texts)
    }
  }

  @Test(arguments: [false, true])
  func aWaitWhoseFolderIsGoneClosesAndKeepsItsMessage(held: Bool) throws {
    var wait = Self.dueWait
    wait.handedFrom = Wait.SessionTarget(id: "s9", name: "asker")
    let text = wait.message(outcome: "the time came", met: true)
    try withStopped(.folderGone, kind: .operator, held: held, { $0.waits = [wait] }) { service, home in
      try onQueue(service) { service.resolveDueWaits(now: nowMs()) }

      #expect(try entry(service).session.waits?.isEmpty != false)
      let resolved = try events(service, ["wait-resolved"])
      #expect(resolved.count == 1)
      #expect(resolved.first?.data["error"]?.string?.contains("is gone") == true, "\(resolved)")
      let texts = (held ? ["held"] : []) + [text]
      try expectWaiting(service, texts)
      #expect(try entry(service).pending.last?.sent?.data["handedFrom"]?.string == "s9")
      try expectRetried(service, home, .folderGone, .wait, texts)
    }
  }

  /// The merge reports the refusal, and claude doesn't start without its message.
  @Test func aMergeWhoseMessageTheStoreRefusesStartsNothing() throws {
    try withStopped(.tmux) { service, home in
      try FileManager.default.removeItem(atPath: "\(home.path)/down")
      try refuseEvents("sent", home)

      #expect(throws: (any Error).self) {
        try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }
      }

      try expectWaiting(service, [])
      #expect(try entry(service).resumeLaunch == nil)
      #expect(try events(service, ["started", "resumed"]).isEmpty)
    }
  }

  /// sbd can exit after the start, and only a stored message comes back then.
  @Test func aMergeStoresItsMessageBeforeTheStart() throws {
    try withStopped(.tmux) { service, home in
      try FileManager.default.removeItem(atPath: "\(home.path)/down")

      _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }

      let log = try events(service, ["sent", "started", "resumed"])
      #expect(log.map(\.kind).first == "sent")
      #expect(log.count == 2)
      try expectWaiting(service, [Self.mergeText])
    }
  }

  /// A refused message must not keep the wait open, because the folder can stay gone.
  @Test func aWaitWhoseMessageTheStoreRefusesStillCloses() throws {
    try withStopped(.folderGone, kind: .operator, { $0.waits = [Self.dueWait] }) { service, home in
      try refuseEvents("sent", home)

      try onQueue(service) { service.resolveDueWaits(now: nowMs()) }

      #expect(try entry(service).session.waits?.isEmpty != false)
      #expect(try events(service, ["wait-resolved"]).count == 1)
      try expectWaiting(service, [])
    }
  }

  /// tmux can start the pane and still report a failure. Claude must not have the message then, because sbd queues it.
  @Test func aMergeStartsClaudeWithoutItsMessage() throws {
    try withStopped(.tmux) { service, home in
      _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }

      let launcher = try String(contentsOfFile: "\(home.path)/sessions/s1/claude.sh", encoding: .utf8)
      #expect(launcher.contains("claude"))
      #expect(!launcher.contains("post-merge"))
      try expectWaiting(service, [Self.mergeText])
    }
  }

  /// The first trigger stays, unless the user caused only the new one.
  @Test(
    arguments: [
      (nil, LaunchTrigger.wait, LaunchTrigger.wait), (LaunchTrigger.send, .wait, .send), (.session, .wait, .session),
      (.schedule, .merge, .merge), (.send, .merge, .send),
    ] as [(LaunchTrigger?, LaunchTrigger, LaunchTrigger)])
  func aKeptMessageFollowsTheTriggerRule(_ row: (LaunchTrigger?, LaunchTrigger, LaunchTrigger)) throws {
    let (earlier, new, retry) = row
    try withStopped(.folderGone) { service, _ in
      try onQueue(service) {
        service.entries["s1"]?.resumeLaunch = earlier
        try service.keepMessage("s1", "go", trigger: new, extra: [:], after: FolderGone(description: "gone"))
      }
      #expect(try entry(service).resumeLaunch == retry)
    }
  }

  /// tmux can report a failure for a start that ran. Its SessionStart ends the wait after that failure, unless a
  /// message still waits for claude.
  @Test(arguments: [true, false])
  func aSessionStartEndsTheWaitAfterAFailureOnceNoMessageWaits(waits: Bool) throws {
    try withStopped(.tmux) { service, _ in
      _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }
      #expect(try entry(service).relaunchFailure != nil)
      if !waits { service.queue.sync { service.entries["s1"]?.pending = [] } }

      let start: JSON = ["hook_event_name": "SessionStart", "session_id": "c-s1", "source": "resume"]
      _ = try onQueue(service) { try service.hook(["session": "s1", "payload": start])?.answer }

      #expect(try (entry(service).relaunchFailure != nil) == waits)
    }
  }

  /// The two tmux errors differ only in a code, so the second one is new.
  @Test func anErrorWithAnotherCodeStartsTheWaitOver() throws {
    try withStopped(.tmux) { service, home in
      func fail(_ code: String) throws {
        try writeStub("\(home.path)/tmux", "echo 'backend error \(code)' >&2; exit 1")
      }
      try fail("0x10")
      _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }
      let first = try #require(try entry(service).relaunchFailure)
      try onQueue(service) { service.relaunchIfDue("s1", now: first.at + first.delayMs) }
      let second = try #require(try entry(service).relaunchFailure)
      #expect(second.delayMs == 2 * Service.relaunchRetryMs)

      try fail("0x20")
      try onQueue(service) { service.relaunchIfDue("s1", now: second.at + second.delayMs) }

      #expect(try entry(service).relaunchFailure?.delayMs == Service.relaunchRetryMs)
    }
  }

  /// Both waits fail in one pass, before the tick tries again.
  @Test func twoWaitsThatFailTogetherDoNotWaitLonger() throws {
    var other = Self.dueWait
    other.id = "w2"
    try withStopped(.folderGone, kind: .operator, { $0.waits = [Self.dueWait, other] }) { service, _ in
      try onQueue(service) { service.resolveDueWaits(now: nowMs()) }

      let e = try entry(service)
      #expect(e.pending.count == 2)
      #expect(e.relaunchFailure?.delayMs == Service.relaunchRetryMs)
    }
  }

  /// On macOS, Foundation's error for the failed write names an address that differs at each try.
  @Test func anErrorThatNamesAnAddressStillWaitsLonger() throws {
    try withStopped(.tmux) { service, home in
      try FileManager.default.createDirectory(
        atPath: "\(home.path)/sessions/s1/claude.sh", withIntermediateDirectories: true)
      _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }

      for delay: Int64 in [10_000, 20_000, 40_000] {
        let failure = try #require(try entry(service).relaunchFailure)
        #expect(failure.error.contains("claude.sh"))
        #expect(failure.delayMs == delay)
        try onQueue(service) { service.relaunchIfDue("s1", now: failure.at + failure.delayMs) }
      }
    }
  }

  /// A folder can stay gone, and each retry on a host runs commands there.
  @Test func theTickWaitsLongerWhileTheErrorStaysTheSame() throws {
    try withStopped(.folderGone) { service, home in
      _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }

      var delays: [Int64] = []
      for _ in 1...7 {
        let failure = try #require(try entry(service).relaunchFailure)
        delays.append(failure.delayMs / 1000)
        try onQueue(service) { service.relaunchIfDue("s1", now: failure.at + failure.delayMs - 1) }
        #expect(try entry(service).relaunchFailure?.at == failure.at)
        try onQueue(service) { service.relaunchIfDue("s1", now: failure.at + failure.delayMs) }
        #expect(try entry(service).relaunchFailure?.at == failure.at + failure.delayMs)
      }

      #expect(delays == [10, 20, 40, 80, 160, 300, 300])

      try FileManager.default.createDirectory(atPath: "\(home.path)/work", withIntermediateDirectories: true)
      try "".write(toFile: "\(home.path)/down", atomically: true, encoding: .utf8)
      let last = try #require(try entry(service).relaunchFailure)
      try onQueue(service) { service.relaunchIfDue("s1", now: last.at + last.delayMs) }

      let changed = try #require(try entry(service).relaunchFailure)
      #expect(changed.error.contains(Failure.tmux.error))
      #expect(changed.delayMs == Service.relaunchRetryMs)
    }
  }

  // MARK: A removal that the user didn't ask for

  enum Waiting: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case nothing = "no message"
    case retried = "a kept message that the tick retries"
    case unretried = "a kept message that the tick does not retry"
    case pasting = "a message whose paste has not ended after the in-flight window"
    case unconfirmed = "a pasted message that claude has not confirmed after the in-flight window"
    case builtIn = "a built-in command inside the in-flight window"
    case builtInLanded = "a built-in command after the in-flight window"
    case turn = "a turn that runs"
    case turnAndKept = "a turn that runs and a kept message"

    var keepsAMessage: Bool { [.retried, .unretried, .turnAndKept].contains(self) }

    /// What holds the removal of the session `name`, or nil when the session goes.
    func reason(_ name: String) -> String? {
      switch self {
      // sbd can miss a UserPromptSubmit, so a message that claude never confirmed must not hold the session forever.
      case .nothing, .unconfirmed, .builtInLanded: nil
      case .turn, .turnAndKept: "the turn of \(name) runs"
      default: "a message waits for \(name)"
      }
    }

    func prepare(_ e: inout Service.Entry, now: Int64) {
      let old = now - 2 * Service.inFlightMs
      switch self {
      case .nothing, .retried: break
      // A launch clears the trigger. When claude exits before SessionStart, it stays clear until the tick notes the exit.
      case .unretried: e.resumeLaunch = nil
      case .pasting:
        e.inFlight = Service.InFlight(old)
        e.pastesOpen = 1
      case .unconfirmed: e.inFlight = Service.InFlight(old)
      case .builtIn: e.inFlight = Service.InFlight(now, startsTurn: false)
      case .builtInLanded: e.inFlight = Service.InFlight(old, startsTurn: false)
      case .turn, .turnAndKept: e.facts.turnRunning = true
      }
    }
  }

  private func landWithFailedStart(_ service: Service) throws {
    _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }
  }

  /// A wait's `rm` and the removal of a Done session would delete the kept message with the session.
  @Test(arguments: Failure.allCases, Waiting.allCases)
  func aRemovalThatNobodyAskedForWaitsForAKeptMessage(_ failure: Failure, _ waiting: Waiting) throws {
    try withStopped(failure) { service, _ in
      if waiting.keepsAMessage { try landWithFailedStart(service) }
      let (verdict, refusal, name) = try onQueue(service) {
        waiting.prepare(&service.entries["s1"]!, now: nowMs())
        let e = service.entries["s1"]!
        let input = service.removalGuardInput("s1", name: e.session.name, worktree: false)
        return (RemovalGuard.check(input), service.notIdle(e)?.description, e.session.name)
      }

      let reason = waiting.reason(name)
      #expect(verdict == reason.map { .hold(reason: $0) } ?? .remove)
      #expect(refusal == reason)
    }
  }

  /// The folder can stay gone, so the kept message must not hold a removal that the user asked for.
  @Test(arguments: [true, false])
  func onlyARemovalThatNobodyAskedForRefusesAKeptMessage(whileIdle: Bool) throws {
    try withStopped(.folderGone) { service, _ in
      try landWithFailedStart(service)

      let refused = try onLargeStack { () throws -> Bool in
        do {
          _ = try service.remove(["session": "s1"], caller: .inProcess, whileIdle: whileIdle)
          return false
        } catch is Service.NotIdleError {
          return true
        }
      }

      #expect(refused == whileIdle)
      #expect(service.queue.sync { service.entries["s1"] != nil } == whileIdle)
      if whileIdle { try expectWaiting(service, [Self.mergeText]) }
    }
  }

  // MARK: Somebody sends it again

  @Test(arguments: [false, true])
  func aWaitWhoseStartFailsInTmuxStaysOpenAndQueuesNothing(held: Bool) throws {
    try withStopped(.tmux, held: held, { $0.waits = [Self.dueWait] }) {
      service, _ in
      try onQueue(service) { service.resolveDueWaits(now: nowMs()) }

      #expect(try entry(service).session.waits?.map(\.id) == ["w1"])
      #expect(try events(service, ["wait-resolved"]).isEmpty)
      try expectWaiting(service, held ? ["held"] : [])
    }
  }

  @Test(arguments: Failure.allCases, [false, true])
  func aSendReportsTheErrorAndQueuesNothing(_ failure: Failure, held: Bool) throws {
    try withStopped(failure, held: held) { service, _ in
      let error = try onQueue(service) { () -> String? in
        do {
          _ = try service.sendRequest(["session": "s1", "text": "go on"], by: .you)
          return nil
        } catch { return "\(error)" }
      }

      #expect(error?.contains(failure.error) == true, "\(error ?? "no error")")
      try expectWaiting(service, held ? ["held"] : [])
    }
  }

  @Test(arguments: Failure.allCases, [false, true])
  func aScheduledRunFailsAndQueuesNothing(_ failure: Failure, held: Bool) throws {
    let schedule = Schedule(id: "l1", prompt: "tick", every: 60_000, next: 1, by: .you, created: 0)
    try withStopped(failure, held: held, { $0.schedules = [schedule] }) { service, _ in
      try onQueue(service) { service.sendAndRecord("s1", schedule, text: "tick", skipped: 0, now: nowMs()) }

      #expect(try events(service, ["schedule-ran"]).map { $0.data["outcome"]?.string } == ["failed"])
      try expectWaiting(service, held ? ["held"] : [])
    }
  }
}
