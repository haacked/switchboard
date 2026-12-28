import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let message = "go on"

/// A resume that fails after sbd cleared the pause loses no message: the message waits first in the queue, or the
/// pause comes back with it (#950).
@Suite(.timeLimit(.minutes(1))) struct ResumeFailureTests {
  /// Runs `body` with a service whose session s1 is paused and stopped in a folder of the home. Its Claude account is
  /// in the home too, so no launch reads the user's own.
  private func withPaused(
    kind: SessionKind = .work, config: [String: JSON] = [:], codexAccount: Bool = false,
    _ change: (inout Session, Home) -> Void = { _, _ in }, _ body: (Service, Home) throws -> Void
  ) throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let account = "\(home.path)/account"
    var s = session("s1", kind)
    s.cwd = "\(home.path)/work"
    s.started = true
    s.claudeConfigDir = account
    s.pause = Pause(by: .you, since: 1)
    for folder in [account, s.cwd] {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    try "{}".write(toFile: "\(account)/.claude.json", atomically: true, encoding: .utf8)
    change(&s, home)
    let homes: JSON = codexAccount ? [.string(account)] : []
    let service = try makeService(home: home, config: config.merging(["codexHomes": homes]) { $1 })
    try service.queue.sync { try service.addEntry(s) }
    try body(service, home)
  }

  /// Resumes s1 and returns the text of the error, or nil when the resume succeeded.
  private func resume(
    _ service: Service, message: String? = nil, by: Author = .you, gone: FolderGone? = nil
  ) throws -> String? {
    try onLargeStack { () -> String? in
      service.queue.sync { () -> String? in
        do {
          try service.unpause("s1", outcome: nil, message: message, trigger: .resume, by: by, from: nil, gone: gone)
          return nil
        } catch {
          return "\(error)"
        }
      }
    }
  }

  private func entry(_ service: Service) throws -> Service.Entry {
    try #require(service.queue.sync { service.entries["s1"] })
  }

  private func events(_ service: Service, _ kinds: [String]) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: "s1", kinds: kinds) }
  }

  /// The message with an image, which sbd pastes after claude starts instead of passing it as the launch's prompt.
  private func imageMessage(_ home: Home) -> String {
    Attachments.message(text: message, paths: ["\(home.attachmentsFolder("s1"))/a.png"])
  }

  /// Queues the message as a send to the paused session does.
  private func hold(_ service: Service, _ text: String) throws {
    try service.queue.sync { _ = try service.deliver("s1", text, by: .you, trigger: .send) }
  }

  /// Adds a session in s1's folder, which `change` makes refuse every start there.
  private func addNeighbor(_ service: Service, _ change: (inout Session) -> Void) throws {
    var other = session("s2", .work)
    other.cwd = try entry(service).session.cwd
    change(&other)
    try service.queue.sync { try service.addEntry(other) }
  }

  private func addReclaimedNeighbor(_ service: Service) throws {
    try addNeighbor(service) {
      $0.reclaim = Box(Reclaim(state: .reclaimed, at: 1, repository: "acme/widgets", paths: []))
    }
  }

  /// Checks that the pause ended, that no start is queued and none ran, and that exactly `texts` wait. A replay of the
  /// log must give the same queue.
  private func expectKept(
    _ service: Service, _ texts: [String], by author: MessageAuthor = .you, launches: Int = 0,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let e = try entry(service)
    let log = try service.queue.sync { try service.store.events(session: "s1") }
    #expect(e.session.pause == nil, sourceLocation: sourceLocation)
    #expect(e.queuedSince == nil, sourceLocation: sourceLocation)
    #expect(log.filter { $0.kind == "unpaused" }.count == 1, sourceLocation: sourceLocation)
    #expect(
      log.filter { ["started", "resumed"].contains($0.kind) }.count == launches, sourceLocation: sourceLocation)
    #expect(e.pending.map(\.text) == texts, sourceLocation: sourceLocation)
    #expect(
      SessionReplay.replaying(log, session: e.session).pending.map(\.text) == texts, sourceLocation: sourceLocation)
    guard !texts.isEmpty else { return }
    let first = e.pending.first?.sent?.data
    #expect(first?["first"]?.bool == true, sourceLocation: sourceLocation)
    #expect(first?["by"]?.string == author.rawValue, sourceLocation: sourceLocation)
  }

  // MARK: The message waits first

  enum Failure: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case folderGone = "sbd finds the folder gone"
    case callerFoundFolderGone = "the caller found the folder gone"
    case reclaimedFolder = "another session's reclaim emptied the folder"
    case unfinishedResume = "another session's resume of the folder is unfinished"
    case codexAccount = "the session's account is a Codex folder"
    case freshConversation = "the store refuses the fresh conversation"
    case liveCapFull = "the live cap is full and the start is refused"
    case image = "tmux fails for a message with an image"
    case launcherFile = "the launcher file can't be written"
    case tmux = "tmux fails"
    case heldMessage = "tmux fails while a message waits"

    var kind: SessionKind { self == .freshConversation ? .operatorChat : .work }
    var tmuxFails: Bool { [.image, .tmux, .heldMessage].contains(self) }
    /// Whether the start fails after sbd stored the `sent` event of the launch's prompt.
    var storedSent: Bool { self == .launcherFile || self == .tmux }

    /// What the error contains. The launcher file's error is Foundation's, which has no fixed text.
    var error: String {
      switch self {
      case .folderGone: "is gone"
      case .callerFoundFolderGone: "can't recreate it"
      case .reclaimedFolder, .liveCapFull: "freed the disk space"
      case .unfinishedResume: "no resume has finished with it"
      case .codexAccount: "Codex"
      case .freshConversation: "can't start the fresh conversation"
      case .image, .tmux, .heldMessage: "tmux new-session"
      case .launcherFile: ""
      }
    }
  }

  @Test(arguments: Failure.allCases)
  func aFailedResumeEndsThePauseAndKeepsItsMessageFirst(_ failure: Failure) throws {
    try withPaused(
      kind: failure.kind, config: failure.tmuxFails ? ["tmux": "/usr/bin/false"] : [:],
      codexAccount: failure == .codexAccount,
      { if failure == .folderGone { $0.cwd = "\($1.path)/gone" } }
    ) { service, home in
      var text = message
      var gone: FolderGone?
      switch failure {
      case .callerFoundFolderGone: gone = FolderGone(description: "sbd can't recreate it")
      case .reclaimedFolder: try addReclaimedNeighbor(service)
      case .liveCapFull:
        try addReclaimedNeighbor(service)
        service.queue.sync { service.liveCap = 0 }
      case .unfinishedResume:
        try addNeighbor(service) {
          $0.repo = "\(home.path)/repo"
          $0.worktreeResuming = true
        }
      case .freshConversation:
        try refuseEvents(ConversationReset.event, home)
        service.queue.sync {
          let mark = service.entries["s1"]?.conversationMark
          service.entries["s1"]?.clearRequest = mark
        }
      case .image: text = imageMessage(home)
      case .launcherFile:
        let folder = home.sessionFolder("s1")
        try FileManager.default.createDirectory(
          atPath: (folder as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "x".write(toFile: folder, atomically: true, encoding: .utf8)
      case .heldMessage: try hold(service, "held")
      case .folderGone, .codexAccount, .tmux: break
      }

      let error = try #require(try resume(service, message: text, gone: gone))

      #expect(failure.error.isEmpty || error.contains(failure.error), "\(error)")
      try expectKept(service, [text] + (failure == .heldMessage ? ["held"] : []))
      let launchSent = try events(service, ["sent"]).first { $0.data["delivery"]?.string == "resumed" }
      let resends = try entry(service).pending.first?.sent?.data["resends"]?.int
      #expect((launchSent != nil) == failure.storedSent)
      #expect(resends == launchSent.map { Int($0.id) })
    }
  }

  /// The resume message also goes ahead of a launch prompt that claude never read.
  @Test(arguments: [false, true])
  func aGoneFolderKeepsTheOrderOfTheWaitingMessages(unreadPrompt: Bool) throws {
    try withService { service, home in
      let sent = try LaunchPromptRequeueTests.resumedWithRunHere(service, cwd: "\(home.path)/gone")
      let launch = try LaunchPromptRequeueTests.lastLaunch(service)
      try service.queue.sync {
        if unreadPrompt {
          LaunchPromptRequeueTests.recordTrustDialog(service, sent, launch: launch)
        } else {
          service.record("s1", "SessionStart", ["session_id": "c-s1"])
          service.record("s1", "exited", [:])
        }
        try service.update("s1") { $0.pause = Pause(by: .you, since: 1) }
      }
      try hold(service, "held 1")
      try hold(service, "held 2")

      let error = try resume(service, message: message)

      #expect(error?.contains("is gone") == true, "\(error ?? "no error")")
      let unread = unreadPrompt ? [LaunchPromptRequeueTests.prompt] : []
      try expectKept(service, [message] + unread + ["held 1", "held 2"], launches: 1)
    }
  }

  @Test func aConditionMetWithTheFolderGoneKeepsItsOutcome() throws {
    let condition = Wait(id: "wb", kind: .date, until: 1, created: 0)
    let pause = Pause(by: .you, since: 1, until: condition)
    try withPaused(
      {
        $0.cwd = "\($1.path)/gone"
        $0.pause = pause
      }
    ) { service, _ in
      #expect(throws: FolderGone.self) {
        try service.queue.sync { _ = try service.resumeOnCondition("s1", condition, outcome: "#123 merged") }
      }

      let text = pause.resumeText(outcome: "#123 merged", override: nil)
      #expect(text.contains("#123 merged"))
      try expectKept(service, [text], by: .sbd)
      #expect(service.queue.sync { service.pauseCondition("s1", "wb") } == nil)
    }
  }

  /// The tick starts claude for a waiting message on its own only when the last claude reported SessionStart or the
  /// failed resume left its trigger.
  @Test(arguments: [Failure.folderGone, .tmux, .heldMessage], [false, true])
  func theTickRetriesAFailedResume(_ failure: Failure, lastClaudeStarted: Bool) throws {
    try withPaused(
      config: failure.tmuxFails ? ["tmux": "/usr/bin/false"] : [:],
      { if failure == .folderGone { $0.cwd = "\($1.path)/gone" } }
    ) { service, _ in
      service.queue.sync {
        service.record("s1", "resumed", ["prompt": .null, "trigger": "send"])
        if lastClaudeStarted { service.record("s1", "SessionStart", ["session_id": "c-s1"]) }
        service.record("s1", "exited", [:])
      }
      if failure == .heldMessage { try hold(service, "held") }

      try #require(try resume(service, message: message) != nil)

      let e = try entry(service)
      let launch = try #require(e.facts.lastLaunch)
      #expect(Service.relaunchTrigger(e, now: launch + 60_000) == .resume)
    }
  }

  /// The resume succeeds while the live cap queues its start, so only its trigger lets the tick start claude after the
  /// queued start fails.
  @Test(arguments: [false, true])
  func theTickRetriesAQueuedStartThatFailed(heldMessage: Bool) throws {
    try withPaused(config: ["tmux": "/usr/bin/false"]) { service, _ in
      service.queue.sync {
        service.record("s1", "resumed", ["prompt": .null, "trigger": "send"])
        service.record("s1", "exited", [:])
        service.liveCap = 0
      }
      if heldMessage { try hold(service, "held") }
      #expect(try resume(service, message: message) == nil)
      #expect(try entry(service).queuedSince != nil)

      try onLargeStack {
        service.queue.sync {
          service.liveCap = nil
          service.runQueuedStarts(now: nowMs())
        }
      }

      let e = try entry(service)
      #expect(e.queuedSince == nil)
      #expect(e.pending.map(\.text) == [message] + (heldMessage ? ["held"] : []))
      let launch = try #require(e.facts.lastLaunch)
      #expect(Service.relaunchTrigger(e, now: launch + 60_000) == .resume)
    }
  }

  /// A folder can stay gone, so the tick must not try the start on every pass.
  @Test func theTickWaitsAfterARetryThatFailed() throws {
    try withPaused({ $0.cwd = "\($1.path)/gone" }) { service, _ in
      try #require(try resume(service, message: message) != nil)
      let now = nowMs()
      #expect(Service.relaunchTrigger(try entry(service), now: now) == .resume)

      service.queue.sync { service.relaunchIfDue("s1", now: now) }

      let e = try entry(service)
      #expect(Service.relaunchTrigger(e, now: now + Service.relaunchRetryMs - 1) == nil)
      #expect(Service.relaunchTrigger(e, now: now + Service.relaunchRetryMs) == .resume)
      try expectKept(service, [message])
    }
  }

  // MARK: claude still runs

  typealias RunningCase = ResumeBeforeStopTests.Case

  static let runningCases = [
    RunningCase(testDescription: "no call since the pause", steps: [.pause], held: []),
    RunningCase(
      testDescription: "a denied call", steps: [.pause, .call("t2")], held: [ResumeBeforeStopTests.resumeText]),
    RunningCase(testDescription: "a resume message", steps: [.pause], resumeMessage: message, held: [message]),
    RunningCase(testDescription: "a pause message", steps: [.pause], pauseMessage: "back", held: ["back"]),
  ]

  /// A claude that the pause never interrupted still gets no default text.
  @Test(arguments: runningCases)
  func aRunningClaudeInAGoneFolderGetsTheTextThatItWouldGetOtherwise(_ c: RunningCase) throws {
    try ResumeBeforeStopTests.withRunningClaude { service, _ in
      for step in c.steps { try ResumeBeforeStopTests.run(step, c, service) }

      let error = try resume(service, message: c.resumeMessage, gone: FolderGone(description: "it is gone"))

      #expect(error == "it is gone")
      try expectKept(service, c.held)
    }
  }

  @Test func aRunningClaudeThatPausedItselfInAGoneFolderGetsTheDefaultText() throws {
    try ResumeBeforeStopTests.withRunningClaude { service, _ in
      let pause = Pause(by: .claude, itself: true, since: 1)
      try service.queue.sync { try service.update("s1") { $0.pause = pause } }

      let error = try resume(service, gone: FolderGone(description: "it is gone"))

      #expect(error == "it is gone")
      try expectKept(service, [pause.resumeText(outcome: nil, override: nil)])
    }
  }

  // MARK: The pause comes back

  enum Refused: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case emptyQueue = "an empty queue"
    case heldMessage = "a message waits"
    case folderGone = "the folder is gone"
    case startRefused = "the start is refused too"
    case liveCapFull = "the live cap is full"
    case image = "claude started before the store refused a message with an image"
    case pauseSaveRefused = "the store refuses to save the pause too"

    /// The start's own error wins over the store's, and it stays after the store works again.
    var startError: String? {
      switch self {
      case .folderGone: "is gone"
      case .startRefused: "freed the disk space"
      case .emptyQueue, .heldMessage, .liveCapFull, .image, .pauseSaveRefused: nil
      }
    }
  }

  /// The pause holds the message here, so only the restored pause can give it to the second resume.
  @Test(arguments: Refused.allCases)
  func aMessageThatTheStoreRefusesKeepsThePauseForAnotherResume(_ row: Refused) throws {
    func makePause(_ home: Home) -> Pause {
      Pause(by: .you, reason: "later", since: 1, message: row == .image ? imageMessage(home) : message)
    }
    let held = row == .heldMessage ? ["held"] : []
    try withPaused(
      {
        $0.pause = makePause($1)
        if row == .folderGone { $0.cwd = "\($1.path)/gone" }
      }
    ) { service, home in
      let pause = makePause(home)
      let text = try #require(pause.message)
      for waiting in held { try hold(service, waiting) }
      if row == .startRefused { try addReclaimedNeighbor(service) }
      if row == .liveCapFull { service.queue.sync { service.liveCap = 0 } }
      try refuseEvents("sent", home)
      if row == .pauseSaveRefused {
        try refuseSessionSaves(home, when: "json_extract(NEW.json, '$.pause') IS NOT NULL")
      }

      let refused = try #require(try resume(service))

      #expect(refused.contains(row.startError ?? "refused"), "\(refused)")
      let kept = try entry(service)
      #expect(kept.session.pause == pause)
      let saved = try service.queue.sync { try service.store.sessions() }.first { $0.id == "s1" }
      #expect(saved?.pause == (row == .pauseSaveRefused ? nil : pause))
      #expect(kept.pending.map(\.text) == held)
      #expect(kept.queuedSince == nil && kept.queuedTrigger == nil && kept.resumeLaunch == nil)
      #expect(try events(service, ["paused", "unpaused"]).last?.kind == "paused")
      #expect(try events(service, ["started", "resumed"]).count == (row == .image ? 1 : 0))

      try allowEvents(home)
      if row == .pauseSaveRefused { try allowSessionSaves(home) }
      let error = try resume(service)

      #expect(row.startError.map { error?.contains($0) == true } ?? (error == nil), "\(error ?? "no error")")
      let after = try entry(service)
      #expect(after.session.pause == nil)
      #expect(try events(service, ["sent"]).filter { $0.data["text"]?.string == text }.count == 1)
      // A start with an empty queue passes the message to claude as its prompt.
      let passedAsPrompt = row == .emptyQueue || row == .pauseSaveRefused
      #expect(after.pending.map(\.text) == (passedAsPrompt ? [] : [text] + held))
      if passedAsPrompt {
        #expect(try events(service, ["started", "resumed"]).map { $0.data["prompt"]?.string } == [message])
      }
    }
  }

  /// Without the denied call or the issued stop, the second resume would send no default text to a running claude.
  @Test(arguments: [false, true])
  func aRestoredPauseStillKnowsWhatItDidToARunningClaude(stopIssued: Bool) throws {
    try ResumeBeforeStopTests.withRunningClaude { service, _ in
      let steps: [ResumeBeforeStopTests.Step] = stopIssued ? [.pause] : [.pause, .call("t2")]
      let c = RunningCase(testDescription: "", steps: steps, held: [])
      for step in steps { try ResumeBeforeStopTests.run(step, c, service) }
      if stopIssued {
        service.queue.sync {
          service.entries["s1"]?.pauseStopIssued = true
          service.entries["s1"]?.pauseStopTriedAt = nowMs()
        }
      }
      let triedAt = try entry(service).pauseStopTriedAt
      try refuseEvents("sent", service.home)
      let refused = try resume(service)
      #expect(refused?.contains("refused") == true, "\(refused ?? "no error")")
      #expect(try entry(service).session.pause != nil)
      #expect(try entry(service).pauseStopTriedAt == triedAt)

      try allowEvents(service.home)
      let error = try resume(service)

      let e = try entry(service)
      #expect(error == nil)
      #expect(e.session.pause == nil)
      #expect(e.pending.map(\.text) == [ResumeBeforeStopTests.resumeText])
      #expect(e.resumeLaunch == (stopIssued ? .resume : nil))
    }
  }

  // MARK: The pause never ends

  private func expectStillPaused(_ service: Service, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let e = try entry(service)
    #expect(e.session.pause == Pause(by: .you, since: 1), sourceLocation: sourceLocation)
    #expect(e.pending.isEmpty, sourceLocation: sourceLocation)
    #expect(try events(service, ["unpaused", "sent"]).isEmpty, sourceLocation: sourceLocation)
  }

  /// The path runs below a plain file, so its lookup fails with ENOTDIR, which doesn't say that the folder is gone.
  @Test func aFolderThatCantBeReadKeepsThePauseAndQueuesNothing() throws {
    try withPaused({ $0.cwd = "\($1.path)/file/below" }) { service, home in
      try "x".write(toFile: "\(home.path)/file", atomically: true, encoding: .utf8)

      let error = try resume(service, message: message)

      #expect(error?.contains("can't be read") == true, "\(error ?? "no error")")
      try expectStillPaused(service)
    }
  }

  @Test func claudeCantResumeAPausedOperatorChat() throws {
    try withPaused(kind: .operatorChat) { service, _ in
      let error = try resume(service, message: message, by: .claude)

      #expect(error == Service.operatorChatSendRefusal)
      try expectStillPaused(service)
    }
  }

  // MARK: tmux after the program started

  /// The pane's program runs once `new-session` succeeds, so a throw after it would make a resume send its message
  /// twice.
  @Test(arguments: ["show-options", "set-environment"])
  func aTmuxCallThatFailsAfterThePaneStartedDoesNotFailTheStart(_ failing: String) throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let log = "\(home.path)/tmux.log"
    var config = Config()
    config.tmux = "\(home.path)/tmux"
    try writeStub(
      "\(home.path)/tmux",
      """
      echo "$*" >> '\(log)'
      case " $* " in
        *" \(failing) "*) echo lost >&2; exit 1 ;;
        *" show-options "*) echo FOO ;;
      esac
      """)
    let host = try TerminalHost(home: home, config: config)

    #expect(throws: Never.self) { try host.create("a", cwd: "/tmp", env: ["FOO": "1"], command: "true") }

    let calls = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n")
    let start = try #require(calls.firstIndex { $0.contains(" new-session ") })
    #expect(calls[start...].contains { $0.contains(" \(failing) ") })
  }
}
