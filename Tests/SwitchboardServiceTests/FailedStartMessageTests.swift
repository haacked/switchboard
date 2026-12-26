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

  /// What a read of the panes shows after a start failed.
  enum PaneRead: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case missing = "no pane"
    case dead = "a dead pane"
    case running = "a pane that runs a program"
    case unreadable = "no answer"

    var showsNoStart: Bool { self == .missing || self == .dead }
  }

  /// Sets what the stub answers to `list-panes`.
  private func setPanes(_ read: PaneRead, _ home: Home) throws {
    switch read {
    case .missing: break
    case .dead, .running:
      try "s1-claude\t7\t\(read == .dead ? 1 : 0)\t0\t1\t\n"
        .write(toFile: "\(home.path)/panes", atomically: true, encoding: .utf8)
    case .unreadable: try "".write(toFile: "\(home.path)/unread", atomically: true, encoding: .utf8)
    }
  }

  /// Runs `body` with a service whose session s1 is stopped. The last claude never reported its SessionStart. While
  /// `<home>/down` exists, each tmux call but `list-panes` fails. `list-panes` prints `<home>/panes`, and fails while
  /// `<home>/unread` exists.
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
    try writeStub(
      "\(home.path)/tmux",
      """
      case "$*" in *list-panes*)
        [ ! -e '\(home.path)/unread' ] || { echo unread >&2; exit 1; }
        [ ! -e '\(home.path)/panes' ] || cat '\(home.path)/panes'
        exit 0 ;;
      esac
      [ ! -e '\(home.path)/down' ] || { echo down >&2; exit 1; }
      """)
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
    #expect(SessionReplay.replaying(log, session: e.session).pending == texts, sourceLocation: sourceLocation)
  }

  private static let dueWait = Wait(id: "w1", kind: .date, until: 1, created: 0)

  private func onQueue<T: Sendable>(_ service: Service, _ body: @escaping () throws -> T) throws -> T {
    nonisolated(unsafe) let body = body
    return try onLargeStack { try service.queue.sync { try body() } }
  }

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
      let sent = try events(service, ["sent"])
      let launch = sent.first { $0.data["delivery"]?.string == "resumed" }
      let kept = try #require(try entry(service).pending.last?.sent)
      #expect((launch != nil) == (failure == .tmux && !held))
      #expect(kept.data["resends"]?.int == launch.map { Int($0.id) })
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

  /// The caller reports the start's error, and the log holds no message that could arrive later.
  @Test func aMessageThatTheStoreRefusesReportsTheStartError() throws {
    try withStopped(.folderGone) { service, home in
      try refuseEvents("sent", home)

      #expect(throws: FolderGone.self) {
        try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }
      }

      try expectWaiting(service, [])
      #expect(try entry(service).resumeLaunch == nil)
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

  /// The live cap queues the start, so the send succeeds before the start fails.
  @Test func aMessageWhoseQueuedStartFailsIsRetried() throws {
    try withStopped(.tmux) { service, _ in
      service.queue.sync { service.liveCap = 0 }
      _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }
      #expect(try entry(service).queuedSince != nil)

      try onQueue(service) {
        service.liveCap = nil
        service.runQueuedStarts(now: nowMs())
      }

      let e = try entry(service)
      #expect(e.queuedSince == nil)
      #expect(e.pending.count == 1)
      #expect(Service.relaunchTrigger(e, now: nowMs() + 60_000) == .merge)
    }
  }

  /// A start can fail after tmux started the pane, and claude then has the message as its prompt. A start without a
  /// prompt gave claude nothing, so its message is always kept.
  @Test(arguments: PaneRead.allCases, [false, true])
  func aMessageThatStartedClaudeIsKeptOnlyWhenThePanesShowNoStart(_ read: PaneRead, held: Bool) throws {
    try withStopped(.tmux, held: held) { service, home in
      try setPanes(read, home)
      let kept = held || read.showsNoStart

      let error = try onLargeStack { () -> String? in
        do {
          _ = try service.landPR("s1", pr: cachePR(), method: .merge)
          return nil
        } catch { return "\(error)" }
      }

      #expect((error == nil) == kept, "\(error ?? "no error")")
      #expect(error?.contains(Failure.tmux.error) != false)
      try expectWaiting(service, (held ? ["held"] : []) + (kept ? [Self.mergeText] : []))
      #expect((try entry(service).resumeLaunch == .merge) == kept)
    }
  }

  /// A start that fails before its tmux command gave claude nothing, so its message is kept without a read of the
  /// panes.
  @Test func aMessageWhoseStartFailsBeforeTmuxIsKeptWhenThePanesGiveNoAnswer() throws {
    try withStopped(.tmux) { service, home in
      try FileManager.default.removeItem(atPath: "\(home.path)/down")
      try setPanes(.unreadable, home)
      try FileManager.default.createDirectory(
        atPath: "\(home.path)/sessions/s1/claude.sh", withIntermediateDirectories: true)

      let attempt = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }

      #expect(attempt.result == .merged)
      try expectWaiting(service, [Self.mergeText])
      #expect(try entry(service).pending.last?.sent?.data["resends"] != nil)
      #expect(try entry(service).relaunchFailure?.error.contains("claude.sh") == true)
    }
  }

  /// Nothing starts such a session again, so each failure is logged and no later message waits longer for it.
  @Test func aQueuedStartWithNoMessageRecordsNoRetryWait() throws {
    try withStopped(.tmux) { service, _ in
      try onQueue(service) {
        service.liveCap = 0
        try service.launch("s1", prompt: nil, trigger: .open)
        #expect(service.entries["s1"]?.queuedSince != nil)
        service.liveCap = nil
        service.runQueuedStarts(now: nowMs())
      }

      let e = try entry(service)
      #expect(e.queuedSince == nil)
      #expect(e.relaunchFailure == nil)
    }
  }

  enum RetryRoom: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case free = "the site has room"
    case full = "the site is full"
  }

  /// The tick would otherwise queue the start again at once, and it would fail again on every tick.
  @Test(arguments: RetryRoom.allCases)
  func aQueuedStartThatFailsWaitsLongerBeforeEachRetry(_ room: RetryRoom) throws {
    try withStopped(.tmux) { service, _ in
      service.queue.sync { service.liveCap = 0 }
      _ = try onLargeStack { try service.landPR("s1", pr: cachePR(), method: .merge) }
      let now = nowMs()
      try onQueue(service) {
        service.liveCap = nil
        service.runQueuedStarts(now: now)
      }

      let first = try #require(try entry(service).relaunchFailure)
      #expect(first.at == now && first.delayMs == Service.relaunchRetryMs)
      #expect(Service.relaunchTrigger(try entry(service), now: now + first.delayMs - 1) == nil)
      #expect(Service.relaunchTrigger(try entry(service), now: now + first.delayMs) == .merge)

      let retry = now + first.delayMs
      try onQueue(service) {
        if room == .full { service.liveCap = 0 }
        service.relaunchIfDue("s1", now: retry)
        if room == .full {
          #expect(service.entries["s1"]?.queuedSince != nil)
          service.liveCap = nil
          service.runQueuedStarts(now: retry)
        }
      }

      let second = try #require(try entry(service).relaunchFailure)
      #expect(second.at == retry && second.delayMs == 2 * Service.relaunchRetryMs)
      #expect(try entry(service).queuedSince == nil)
      try expectWaiting(service, [Self.mergeText])
    }
  }

  struct TriggerRow: Sendable, CustomTestStringConvertible {
    var kept: LaunchTrigger?
    var new: LaunchTrigger
    var retry: LaunchTrigger

    var testDescription: String { "\(kept?.rawValue ?? "none") then \(new.rawValue)" }

    static let all = [
      TriggerRow(kept: nil, new: .wait, retry: .wait),
      TriggerRow(kept: nil, new: .send, retry: .send),
      TriggerRow(kept: .send, new: .wait, retry: .send),
      TriggerRow(kept: .wait, new: .send, retry: .send),
      TriggerRow(kept: .wait, new: .schedule, retry: .wait),
      TriggerRow(kept: .send, new: .merge, retry: .send),
    ]
  }

  enum TriggerSetter: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case queuedSend = "a send behind the live cap"
    case keptMessage = "a kept message"
  }

  /// The tick's retry records the trigger that `queueStart` would keep for the queued start.
  @Test(arguments: TriggerRow.all, TriggerSetter.allCases)
  func theRetryKeepsTheTriggerThatTheQueuedStartKeeps(_ row: TriggerRow, _ setter: TriggerSetter) throws {
    try withStopped(.tmux) { service, _ in
      try onQueue(service) {
        service.liveCap = 0
        if let kept = row.kept { _ = try service.deliver("s1", "first", by: .you, trigger: kept) }
        switch setter {
        case .queuedSend: _ = try service.deliver("s1", "second", by: .sbd, trigger: row.new)
        case .keptMessage:
          try service.keepMessage(
            "s1", "second", trigger: row.new, extra: [:], after: FolderGone(description: "the folder is gone"))
        }
      }

      let e = try entry(service)
      #expect(e.resumeLaunch == row.retry)
      if setter == .queuedSend { #expect(e.queuedTrigger == row.retry) }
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
