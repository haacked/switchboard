import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// The user answers the card of a host session's request to start a session on this Mac.

private let mini = SiteKey.host("mini")

/// How the app answers a card: the card's buttons, or an option of the Inbox item.
private enum Way: String, CaseIterable, CustomTestStringConvertible {
  case answer, choose
}

/// The config that keeps mini's link down, a request that waits for it short, and `load` away from the user's accounts.
private let answerConfig: [String: JSON] = [
  "ssh": "/usr/bin/false", "hostWaitSeconds": 0, "hostReadSeconds": 1, "triage": ["enabled": false],
  "usage": ["pollSeconds": 0, "keychain": false], "docket": ["pollSeconds": 0], "slack": ["pollSeconds": 0],
  "snapshotEvery": 0,
]

/// A bench whose test process is the app.
private func withAnswerBench(_ extra: [String: JSON] = [:], _ body: (LocalStartBench) throws -> Void) throws {
  try withLocalStartBench(answerConfig.merging(extra) { $1 }) { b in
    let app = try b.service.trustTestProcessAsTheApp()
    defer { app.remove() }
    try body(b)
  }
}

extension LocalStartBench {
  /// The request of the app that answers the card, which is the item that the session shows.
  fileprivate func request(
    _ card: Int, _ behavior: String, by way: Way, _ more: [String: JSON] = [:], session: String = "m1"
  ) throws -> Request {
    switch way {
    case .answer:
      let args: [String: JSON] = [
        "session": .string(session), "card": .number(Double(card)), "behavior": .string(behavior),
      ]
      return Request(op: "answer", args: .object(args.merging(more) { $1 }))
    case .choose:
      let item = try service.shownItem(session)
      let at = try #require(item.options.firstIndex { $0.action.rawValue == behavior }, "\(item.options)")
      let args: [String: JSON] = [
        "session": .string(session), "ref": .string(item.ref), "option": .string(String(at + 1)),
        "label": .string(item.options[at].label), "action": .string(behavior),
      ]
      return Request(op: "choose", args: .object(args.merging(more) { $1 }))
    }
  }

  /// The app's answer to the card.
  fileprivate func answer(
    _ card: Int, _ behavior: String = "allow", by way: Way = .answer, _ more: [String: JSON] = [:],
    session: String = "m1"
  ) throws -> Response {
    service.handleOnLargeStack(
      try request(card, behavior, by: way, more, session: session), caller: testProcessAsApp)
  }

  fileprivate func proposal(_ session: String = "m1") throws -> LocalStartProposal {
    try service.queue.sync {
      try #require(service.entries[session]?.facts.cards.first { $0.kind == .localStart }?.localStart?.value)
    }
  }

  /// Opens a card on m2 with a changed copy of m1's request.
  fileprivate func openedCopy(_ change: (inout LocalStartProposal) -> Void) throws -> Int {
    _ = try opened()
    var copy = try proposal()
    change(&copy)
    let data = try JSON(encoding: copy)
    return service.queue.sync { Int(service.record("m2", "local_start_proposed", data).id) }
  }

  fileprivate func claim(_ card: Int, on session: String = "m1") {
    service.queue.sync { _ = service.record(session, "local_start_claimed", ["card": .number(Double(card))]) }
  }

  /// The decisions of the card, oldest first.
  fileprivate func decisions(_ card: Int) throws -> [Event] {
    try events("local_start_decided").filter { $0.data["card"]?.int == card }
  }

  /// The card's one decision, once a recovery recorded it.
  fileprivate func recovered(_ card: Int, sourceLocation: SourceLocation = #_sourceLocation) throws -> Event {
    _ = waitUntil(seconds: 10) { (try? decisions(card).isEmpty) == false }
    let all = try decisions(card)
    #expect(all.count <= 1, "\(all)", sourceLocation: sourceLocation)
    return try #require(all.first, "nothing decided the claimed card", sourceLocation: sourceLocation)
  }

  /// The saved sessions that the bench didn't make.
  fileprivate func made() throws -> [Session] {
    let own: Set<String> = ["m1", "m2", "m3", "m4", "o1", "b1", "l1"]
    return try service.queue.sync { try service.store.sessions() }.filter { !own.contains($0.id) }
  }

  fileprivate func launches(_ id: String) throws -> [Event] {
    try events().filter { $0.session == id && ["started", "resumed"].contains($0.kind) }
  }

  fileprivate func launcher(_ id: String) throws -> String {
    try String(contentsOfFile: "\(home.path)/sessions/\(id)/claude.sh", encoding: .utf8)
  }

  /// Starts the card's session as an approval does, and records no decision, as when sbd stops before it can.
  fileprivate func startWithoutDecision(_ card: Int) throws {
    let args = try #require(try proposal().newSession())
    claim(card)
    nonisolated(unsafe) let service = service
    _ = try? onLargeStack {
      try service.startOnce(
        args, origin: .mac, promptBy: Service.PromptAuthor(by: .claude, from: "m1"), approved: true)
    }
  }

  // MARK: Expectations

  /// Expects an open card that nobody claimed and that a later answer can still decide.
  fileprivate func expectOpen(_ card: Int, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let open = try cards().first { $0["id"]?.int == card }
    #expect(open != nil, "the card closed", sourceLocation: sourceLocation)
    #expect(open?["starting"]?.bool != true, "the card is claimed", sourceLocation: sourceLocation)
    #expect(try decisions(card).isEmpty, sourceLocation: sourceLocation)
  }

  /// Expects that the app's allow still works, so that an earlier refusal is no refusal of everything.
  fileprivate func expectAllowWorks(_ card: Int, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let answer = try answer(card)
    #expect(answer.ok, "the app's allow failed: \(answer.error ?? "")", sourceLocation: sourceLocation)
    #expect(try made().count == 1, sourceLocation: sourceLocation)
  }

  /// Expects one session with the settings that the card showed, in a worktree on the card's branch and commit.
  fileprivate func expectMade(
    _ shown: LocalStartProposal, sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> Session {
    let mac = try #require(shown.mac, sourceLocation: sourceLocation)
    let all = try made()
    #expect(all.count == 1, sourceLocation: sourceLocation)
    let s = try #require(all.first, "no session started", sourceLocation: sourceLocation)
    #expect(s.siteKey == nil, sourceLocation: sourceLocation)
    #expect(s.name == shown.request.name, sourceLocation: sourceLocation)
    #expect(s.branch == shown.request.branch, sourceLocation: sourceLocation)
    #expect(real(s.cwd) == real(mac.worktree), sourceLocation: sourceLocation)
    #expect(s.model == mac.model, sourceLocation: sourceLocation)
    #expect(s.claudeConfigDir.map(real) == real(mac.account), sourceLocation: sourceLocation)
    #expect(s.parent == nil, sourceLocation: sourceLocation)
    #expect(s.group == nil, sourceLocation: sourceLocation)
    let modes = [s.autoMode, s.planMode, s.manualMode].map { $0 == true }
    #expect(
      modes == [mac.mode == .auto, mac.mode == .plan, mac.mode == .manual], "\(mac.mode): \(modes)",
      sourceLocation: sourceLocation)
    #expect(
      try SwitchboardServiceTests.git(mac.worktree, "rev-parse", "HEAD") == mac.baseCommit,
      sourceLocation: sourceLocation)
    #expect(
      try SwitchboardServiceTests.git(mac.worktree, "branch", "--show-current") == shown.request.branch,
      sourceLocation: sourceLocation)
    return s
  }

  /// Expects one launch of the session's claude, with the card's mode, model, arguments, and account. Returns the data
  /// of its event.
  fileprivate func expectLaunched(
    _ shown: LocalStartProposal, _ s: Session, sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> JSON {
    let mac = try #require(shown.mac, sourceLocation: sourceLocation)
    let launches = try launches(s.id)
    #expect(launches.count == 1, sourceLocation: sourceLocation)
    let launch = try #require(launches.first?.data, sourceLocation: sourceLocation)
    let flag =
      switch mac.mode {
      case .auto: PermissionMode.auto
      case .plan: PermissionMode.plan
      case .manual: PermissionMode.manual
      }
    #expect(launch["permission_mode"]?.string == flag, sourceLocation: sourceLocation)
    let words = try launcher(s.id)
    #expect(words.contains(mac.model), sourceLocation: sourceLocation)
    // `withLocalStartBench` sets this argument, and a manual start takes none.
    #expect(
      words.contains("--zq-claude-arg") == (mac.claudeArgs == ["--zq-claude-arg"]), sourceLocation: sourceLocation)
    let pane = git.paneStarts.last { $0.name == "\(s.id)-claude" }
    #expect(pane?.args.contains("CLAUDE_CONFIG_DIR=\(mac.account)") == true, sourceLocation: sourceLocation)
    return launch
  }

  /// Expects one session that is what the card showed, a launch with the prompt, and the decision `approved`.
  @discardableResult
  fileprivate func expectStarted(
    _ shown: LocalStartProposal, _ card: Int, sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> Session {
    let s = try expectMade(shown, sourceLocation: sourceLocation)
    let launch = try expectLaunched(shown, s, sourceLocation: sourceLocation)
    #expect(launch["prompt"]?.string == shown.request.prompt, sourceLocation: sourceLocation)
    #expect(launch["promptBy"] == "claude", sourceLocation: sourceLocation)
    #expect(launch["promptFrom"] == "m1", sourceLocation: sourceLocation)
    #expect(try launcher(s.id).contains(shown.request.prompt), sourceLocation: sourceLocation)

    #expect(try events("child").isEmpty, "the caller got the session as its child", sourceLocation: sourceLocation)
    #expect(try decisions(card).map { $0.data["decision"] } == ["approved"], sourceLocation: sourceLocation)
    #expect(try cards().isEmpty, sourceLocation: sourceLocation)
    return s
  }

  /// Expects what the host reads of the card: the decision, and nothing of this Mac.
  fileprivate func expectStatus(
    _ card: Int, _ decision: String, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let status = try status(.number(Double(card)))
    #expect(
      status.result == ["pending": .number(Double(card)), "decision": .string(decision)], "\(status)",
      sourceLocation: sourceLocation)
  }

  /// Expects that the event holds the reason for this Mac.
  fileprivate func expectError(_ decided: Event?, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(
      decided?.data["error"]?.string?.isEmpty == false, "\(decided?.data.text ?? "")", sourceLocation: sourceLocation)
  }
}

/// The user allows or denies a card.
@Suite struct LocalStartAnswerTests {
  // MARK: Allow

  @Test(
    .timeLimit(.minutes(1)), arguments: Way.allCases,
    [["planMode": true], ["autoMode": true], ["autoMode": false]] as [[String: JSON]])
  fileprivate func anAllowStartsWhatTheCardShowed(way: Way, mode: [String: JSON]) throws {
    try withAnswerBench { b in
      let card = try b.opened(
        "robin/new", ["base": "origin/release", "name": "new work", "model": "sonnet"].merging(mode) { $1 })
      let shown = try b.proposal()

      let answer = try b.answer(card, by: way)

      #expect(answer.ok, "\(answer.error ?? "")")
      let made = try b.expectStarted(shown, card)
      #expect(try b.decisions(card).first?.data.text.contains(made.id) == true, "the event doesn't name the session")
      #expect(try b.events("local_start_claimed").map(\.session) == ["m1"])
      try b.expectStatus(card, "approved")
    }
  }

  /// A card without a base, a name, a model, or a mode shows what sbd picked.
  @Test(.timeLimit(.minutes(1)))
  func anAllowStartsTheDefaultsThatTheCardShowed() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()

      #expect(try b.answer(card).ok)

      try b.expectStarted(shown, card)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theCallerCannotReachTheNewSession() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try #require(try b.answer(card).ok)
      let made = try #require(try b.made().first).id

      for (op, more) in [("get", [:]), ("send", ["text": "hello"]), ("stop", [:])] as [(String, [String: JSON])] {
        let answer = try b.send(op, more.merging(["session": .string(made)]) { $1 }, from: "m1")

        #expect(!answer.ok, "\(op): \(answer)")
      }
      let listed = try b.send("ls", [:], from: "m1")
      #expect(!(try JSON(encoding: listed).text.contains(made)))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aCardWithoutAPlanCanOnlyBeDenied() throws {
    try withAnswerBench { b in
      let card = try b.openedCopy { $0.mac = nil }

      #expect(try !b.answer(card, session: "m2").ok)

      #expect(try b.decisions(card).isEmpty)
      #expect(try b.events("local_start_claimed").isEmpty)
      #expect(try b.cards("m2").count == 1)
      #expect(try b.made().isEmpty)
      #expect(try b.answer(card, "deny", session: "m2").ok)
      #expect(try b.cards("m2").isEmpty)
    }
  }

  /// The app sends the answer again when the first reply got lost.
  @Test(.timeLimit(.minutes(1)), arguments: ["allow", "deny"])
  func anAnswerAfterTheAllowChangesNothing(behavior: String) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      #expect(try b.answer(card).ok)

      let again = try b.answer(card, behavior)

      #expect(!again.ok)
      try b.expectStarted(shown, card)
    }
  }

  /// The cap delays the launch and not the decision. The one live session of this Mac is l1.
  @Test(.timeLimit(.minutes(1)))
  func anAllowedStartThatWaitsUnderTheLiveCapIsApproved() throws {
    try withAnswerBench(["liveCap": 1]) { b in
      b.git.showPane("l1-claude", pid: 4242)
      let card = try b.opened()

      let answer = try b.answer(card)

      #expect(answer.ok, "\(answer.error ?? "")")
      let made = try b.made()
      #expect(made.count == 1)
      let id = try #require(made.first?.id)
      #expect(b.service.queue.sync { b.service.entries[id]?.queuedSince } != nil)
      #expect(try b.launches(id).isEmpty)
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["approved"])
    }
  }

  /// A start that waited gets its prompt as a paste. The defaults that changed during the wait don't reach it.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [["planMode": true], ["autoMode": true], ["autoMode": false]] as [[String: JSON]])
  func aStartThatWaitedUnderTheLiveCapIsWhatTheCardShowed(mode: [String: JSON]) throws {
    try withAnswerBench(["liveCap": 1, "pasteSettleSeconds": 0]) { b in
      let service = b.service
      let text = "Fix the login page.\n- !ls\n\n\tcafe\u{301}, then:\n/help;"
      b.git.showScreen(promptBoxScreen())
      b.git.showPane("l1-claude", pid: 4242)
      let card = try b.opened(
        "robin/new",
        ["base": "origin/release", "name": "new work", "model": "sonnet", "prompt": .string(text)]
          .merging(mode) { $1 })
      let shown = try b.proposal()
      try #require(try b.answer(card).ok)
      let made = try b.expectMade(shown)
      try #require(try b.launches(made.id).isEmpty)

      let other = "\(b.root)/other-account"
      try makeClaudeAccount(other)
      b.git.showNoPane()
      service.queue.sync {
        service.chosenAccount = ClaudeAccount(folder: other)
        service.defaultAutoMode = shown.mac?.mode == .manual
        service.mac.snapshot.panes["l1-claude"] = nil
        service.runQueuedStarts(now: nowMs())
      }

      let launch = try b.expectLaunched(shown, try b.expectMade(shown))
      #expect(launch["prompt"] == .null)
      #expect(try !b.launcher(made.id).contains("Fix the login page."))
      #expect(b.git.typed.isEmpty)

      service.queue.sync {
        service.mac.snapshot.panes["\(made.id)-claude"] = live(4243)
        service.mac.snapshot.claudePids[made.id] = 4243
        service.mac.snapshot.taken = .max
        service.record(made.id, "SessionStart", ["session_id": .string(made.claudeSessionId), "source": "startup"])
        service.deliverPending(made.id, after: 0)
      }
      #expect(waitUntil(seconds: 10) { (try? b.events("delivered").isEmpty) == false })

      let typed = b.git.typed
      let commands = typed.compactMap { command in
        ["load-buffer", "paste-buffer", "Enter"].first(where: command.args.contains)
      }
      #expect(commands == ["load-buffer", "paste-buffer", "Enter"], "\(typed)")
      #expect(typed.count == 3)
      #expect(typed.first?.input == Data(text.utf8))
      // tmux then marks the whole text as one paste.
      #expect(typed.dropFirst().first?.args.contains("-p") == true)
      #expect(service.queue.sync { service.entries[made.id]?.pending.isEmpty } == true)
      let sent = try b.events("sent").filter { $0.session == made.id }.map(\.data)
      #expect(sent.count == 1)
      #expect(sent.first?["by"] == "claude")
      #expect(sent.first?["from"] == "m1")
    }
  }

  // MARK: Deny

  @Test(.timeLimit(.minutes(1)), arguments: Way.allCases)
  fileprivate func aDenyClosesTheCardAndStartsNothing(way: Way) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let before = try b.untouched()

      let answer = try b.answer(card, "deny", by: way)

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["denied"])
      #expect(try b.events("local_start_claimed").isEmpty)
      #expect(try b.cards().isEmpty)
      #expect(try b.untouched() == before)
      #expect(b.git.paneStarts.isEmpty)
      try b.expectStatus(card, "denied")
      #expect(try b.ask("robin/second").error?.contains("denied") == true)
      #expect(try !b.answer(card).ok)
      #expect(try b.made().isEmpty)
    }
  }

  // MARK: The link

  /// `answer` reads the host of every other card's session first, and that read fails while the link is down.
  @Test(.timeLimit(.minutes(1)), arguments: Way.allCases, ["allow", "deny"])
  fileprivate func anAnswerNeedsNoLink(way: Way, behavior: String) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let link = try #require(b.service.sites.link(mini))
      try #require(link.status.state != .connected)

      let answer = try b.answer(card, behavior, by: way)

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(link.status.state != .connected)
      #expect(try b.made().count == (behavior == "allow" ? 1 : 0))
      #expect(try b.cards().isEmpty)
    }
  }

  // MARK: Who may answer

  private enum Stranger: String, CaseIterable, CustomTestStringConvertible {
    case hostSession, unplacedHostClient, macSession, terminal, sbdItself, phonePage, phoneChoice

    /// Sends the app's request as this client.
    func send(_ request: Request, in b: LocalStartBench) throws -> Response {
      let args = request.args.object ?? [:]
      switch self {
      case .hostSession: return try b.send(request.op, args, from: "m1")
      case .unplacedHostClient: return b.service.handleOnLargeStack(request, origin: .remote(mini))
      case .macSession:
        b.git.showPane("l1-claude", pid: Int(getpid()))
        defer { b.git.showNoPane() }
        try #require(
          try b.service.sender(of: request.op, origin: .mac, caller: testProcessAsApp) == .session("l1"))
        return b.service.handleOnLargeStack(request, caller: testProcessAsApp)
      case .terminal: return b.service.handleOnLargeStack(request, caller: .client(pid: Int(getpid())))
      case .sbdItself: return b.service.handleOnLargeStack(request)
      case .phonePage: return b.service.handleOnLargeStack(request, caller: .web(device: "phone-1"))
      case .phoneChoice: return b.service.handleOnLargeStack(request, caller: .web(device: "phone-1", chosen: true))
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Stranger.allCases, Way.allCases)
  private func onlyTheAppAnswers(stranger: Stranger, way: Way) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let (events, before) = (try b.events(), try b.untouched())

      for behavior in ["allow", "deny"] {
        let answer = try stranger.send(try b.request(card, behavior, by: way), in: b)

        #expect(!answer.ok, "\(behavior): \(answer)")
        #expect(try b.events() == events, "\(behavior)")
        #expect(try b.untouched() == before, "\(behavior)")
        try b.expectOpen(card)
      }
      #expect(b.git.paneStarts.isEmpty)
      try b.expectAllowWorks(card)
    }
  }

  /// Fields that say who sent a request. They can only take away from what the app may do.
  @Test(
    .timeLimit(.minutes(1)), arguments: Way.allCases,
    [["group": "g1"], ["insideClaude": true], ["by": "claude"], ["caller": "m1"], ["caller": "l1"]]
      as [[String: JSON]])
  fileprivate func aRequestThatNamesAnotherSenderIsRefused(way: Way, more: [String: JSON]) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let events = try b.events()

      for behavior in ["allow", "deny"] {
        let answer = try b.answer(card, behavior, by: way, more)

        #expect(!answer.ok, "\(behavior): \(answer)")
        #expect(try b.events() == events, "\(behavior)")
        try b.expectOpen(card)
      }
      #expect(try b.made().isEmpty)
      try b.expectAllowWorks(card)
    }
  }

  /// The card offers Allow and Deny, and nothing else. An extra that sbd ignored would let the user think it applied.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ["behavior": .null], ["behavior": "maybe"], ["behavior": "approved"], ["behavior": true],
      ["answers": ["Allow"]], ["behavior": "deny", "answers": ["Deny"]], ["message": "go on"],
      ["behavior": "deny", "message": "not now"], ["autoMode": true], ["always": true],
    ] as [[String: JSON]])
  func anAnswerWithAnythingButAllowOrDenyIsRefused(more: [String: JSON]) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let events = try b.events()

      let answer = try b.answer(card, "allow", more)

      #expect(!answer.ok, "\(answer)")
      #expect(try b.events() == events)
      try b.expectOpen(card)
      #expect(try b.made().isEmpty)
      try b.expectAllowWorks(card)
    }
  }

  /// The app adds the place of the click to both requests.
  @Test(.timeLimit(.minutes(1)), arguments: Way.allCases, ["allow", "deny"])
  fileprivate func anAnswerMayNameThePlaceOfTheClick(way: Way, behavior: String) throws {
    try withAnswerBench { b in
      let card = try b.opened()

      let answer = try b.answer(card, behavior, by: way, ["place": "inbox"])

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(try b.made().count == (behavior == "allow" ? 1 : 0))
    }
  }

  /// The session's only card would otherwise answer for a card that the request doesn't name.
  @Test(.timeLimit(.minutes(1)), arguments: [.null, "1", "", true] as [JSON])
  func anAnswerThatNamesNoCardNumberIsRefused(card named: JSON) throws {
    try withAnswerBench { b in
      let card = try b.opened()

      for behavior in ["allow", "deny"] {
        #expect(try !b.answer(card, behavior, ["card": named]).ok)
      }

      try b.expectOpen(card)
      #expect(try b.made().isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["allow", "deny"])
  func aCardOfAnotherSessionIsNotAnswered(behavior: String) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let events = try b.events()

      #expect(try !b.answer(card, behavior, session: "m2").ok)
      #expect(try !b.answer(999_999, behavior).ok)

      #expect(try b.events() == events)
      try b.expectOpen(card)
      try b.expectAllowWorks(card)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["allow", "deny"])
  func anAnswerWhileTheCallerIsRemovedIsRefused(behavior: String) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      b.service.queue.sync { _ = b.service.removing.insert("m1") }

      let answer = try b.answer(card, behavior)

      #expect(!answer.ok)
      #expect(try b.made().isEmpty)
      try b.expectOpen(card)
      b.service.queue.sync { _ = b.service.removing.remove("m1") }
      try b.expectAllowWorks(card)
    }
  }

  // MARK: Expiry

  @Test(.timeLimit(.minutes(1)), arguments: Way.allCases)
  fileprivate func anAllowAfterTheExpiryStartsNothing(way: Way) throws {
    try withAnswerBench { b in
      let card = try b.openedCopy { $0.expires = nowMs() - 1 }
      let before = try b.untouched()

      let answer = try b.answer(card, by: way, session: "m2")

      #expect(!answer.ok)
      #expect(answer.error?.contains("expired") == true, "\(answer)")
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["expired"])
      #expect(try b.events("local_start_claimed").isEmpty)
      #expect(try b.cards("m2").isEmpty)
      #expect(try b.untouched() == before)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aDenyAfterTheExpiryClosesTheCard() throws {
    try withAnswerBench { b in
      let card = try b.openedCopy { $0.expires = nowMs() - 1 }

      #expect(try b.answer(card, "deny", session: "m2").ok)

      #expect(try b.decisions(card).map { $0.data["decision"] } == ["denied"])
      #expect(try b.made().isEmpty)
    }
  }

  // MARK: The store

  @Test(.timeLimit(.minutes(1)), arguments: Way.allCases)
  fileprivate func aStoreThatRefusesTheClaimStartsNothing(way: Way) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let before = try b.untouched()
      try refuseEvents("local_start_claimed", b.home)

      let answer = try b.answer(card, by: way)

      #expect(!answer.ok)
      #expect(try b.untouched() == before)
      #expect(b.git.paneStarts.isEmpty)
      try b.expectOpen(card)
      try allowEvents(b.home)
      try b.expectAllowWorks(card)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStoreThatRefusesTheExpiryStartsNothing() throws {
    try withAnswerBench { b in
      let card = try b.openedCopy { $0.expires = nowMs() - 1 }
      let before = try b.untouched()
      try refuseEvents("local_start_decided", b.home)

      #expect(try !b.answer(card, session: "m2").ok)

      #expect(try b.untouched() == before)
      #expect(try b.events("local_start_claimed").isEmpty)
      #expect(b.git.paneStarts.isEmpty)
      try allowEvents(b.home)
    }
  }

  /// A deny that only memory holds would come back as an open card after a restart.
  @Test(.timeLimit(.minutes(1)))
  func aStoreThatRefusesTheDenyLeavesTheCardOpen() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try refuseEvents("local_start_decided", b.home)

      let answer = try b.answer(card, "deny")

      #expect(!answer.ok)
      try b.expectOpen(card)
      try allowEvents(b.home)
      #expect(try b.answer(card, "deny").ok)
      #expect(try b.cards().isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStoreThatRefusesTheSessionFailsTheStart() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try refuseSessionSaves(b.home)

      let answer = try b.answer(card)

      #expect(!answer.ok)
      #expect(try b.made().isEmpty)
      #expect(b.git.paneStarts.isEmpty)
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["failed"])
      b.expectError(try b.decisions(card).first)
      try b.expectStatus(card, "failed")
    }
  }

  /// The session runs, and only the next start of sbd can record it.
  @Test(.timeLimit(.minutes(1)))
  func aStoreThatRefusesTheApprovalStillEndsWithOneSession() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      try refuseEvents("local_start_decided", b.home)
      _ = try b.answer(card)
      #expect(try b.made().count == 1)
      try allowEvents(b.home)

      let b = try b.relaunched()

      #expect(try b.recovered(card).data["decision"] == "approved")
      try b.expectStarted(shown, card)
    }
  }

  /// How a claimed start ends while the store refuses its decision.
  private enum Unstored: String, CaseIterable, CustomTestStringConvertible {
    case approved, approvedWithAnError, failed

    var testDescription: String { rawValue }
    var decision: String { self == .failed ? "failed" : "approved" }
  }

  /// The ids of the cards whose decision waits for the store.
  private func waiting(_ b: LocalStartBench) -> [Int] {
    b.service.queue.sync { b.service.unstoredLocalStartDecisions.keys.map { Int($0) }.sorted() }
  }

  private func storeDecisions(_ b: LocalStartBench) {
    b.service.queue.sync { b.service.storeLocalStartDecisions() }
  }

  private func expectClaimed(
    _ card: Int, _ b: LocalStartBench, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    #expect(try b.cards().map { $0["starting"] } == [true], sourceLocation: sourceLocation)
    #expect(try b.decisions(card).isEmpty, sourceLocation: sourceLocation)
    #expect(waiting(b) == [card], sourceLocation: sourceLocation)
    try b.expectStatus(card, "pending", sourceLocation: sourceLocation)
  }

  /// A host that read a decision from memory could read another one after a restart. So the card stays open, and no
  /// answer and no expiry decides it a second time.
  @Test(.timeLimit(.minutes(1)), arguments: Unstored.allCases)
  private func aDecisionThatTheStoreRefusesWaitsForTheStore(_ end: Unstored) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try refuseEvents("local_start_decided", b.home)
      if end == .approvedWithAnError { b.git.failStarts(of: .claude) }
      if end == .failed { try refuseSessionSaves(b.home) }

      let answer = try b.answer(card)

      #expect(answer.ok == (end == .approved), "\(answer)")
      try expectClaimed(card, b)
      #expect(try b.status(.number(Double(card)), from: "m2").error == "no request \(card) of yours")
      storeDecisions(b)
      b.service.queue.sync { b.service.expireLocalStarts(now: .max) }
      for behavior in ["allow", "deny"] {
        #expect(try b.answer(card, behavior).error?.contains("you already allowed card \(card)") == true)
      }
      try expectClaimed(card, b)
      #expect(try b.ask("robin/second").error?.contains("still waits for the user") == true)
      let made = try b.made().first?.id

      try allowEvents(b.home)
      b.service.tick()

      #expect(try b.cards().isEmpty)
      #expect(waiting(b).isEmpty)
      let decided = try b.decisions(card)
      #expect(decided.map { $0.data["decision"] } == [.string(end.decision)])
      #expect(decided.first?.data["session"]?.string == made)
      if end != .approved { b.expectError(decided.first) }
      try b.expectStatus(card, end.decision)
    }
  }

  /// A card of the caller while the store's events can't be read.
  private enum Polled: String, CaseIterable, CustomTestStringConvertible {
    case open, waiting, closed, unknown

    var testDescription: String { rawValue }
    var isOpen: Bool { self == .open || self == .waiting }
  }

  /// sbd holds an open card in memory, so a poll of it needs no read. Only the store says how a card closed.
  @Test(.timeLimit(.minutes(1)), arguments: Polled.allCases)
  private func aPollReadsTheStoreOnlyForACardThatIsNotOpen(_ polled: Polled) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      if polled == .waiting {
        try refuseEvents("local_start_decided", b.home)
        #expect(try b.answer(card).ok)
      }
      if polled == .closed { #expect(try b.answer(card, "deny").ok) }
      try hideEvents(b.home)

      let status = try b.status(.number(Double(polled == .unknown ? card + 1 : card)))

      try showEvents(b.home)
      #expect(try b.events("local_start_decided").count == (polled == .closed ? 1 : 0))
      if polled.isOpen {
        #expect(status.result == ["pending": .number(Double(card)), "decision": "pending"], "\(status)")
      } else {
        #expect(status.error?.contains("sbd couldn't read or store the request") == true, "\(status)")
      }
    }
  }

  /// The host never read `approved`, and the user removed the session since. sbd still stores what the start did.
  @Test(.timeLimit(.minutes(1)))
  func aSessionRemovedWhileItsDecisionWaitsIsStillApproved() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try refuseEvents("local_start_decided", b.home)
      #expect(try b.answer(card).ok)
      let made = try #require(try b.made().first).id
      try b.service.queue.sync { try b.service.forgetSession(made, resolving: []) }
      try allowEvents(b.home)

      storeDecisions(b)

      let decided = try b.decisions(card)
      #expect(decided.map { $0.data["decision"] } == ["approved"])
      #expect(decided.first?.data["session"]?.string == made)
      let b = try b.relaunched()
      #expect(try b.decisions(card).count == 1)
      #expect(try b.cards().isEmpty)
      try b.expectStatus(card, "approved")
    }
  }

  /// The store holds the claim only, so the recovery decides the card, and its decision waits in turn.
  @Test(.timeLimit(.minutes(1)))
  func aRestartWhileADecisionWaitsDecidesTheCardOnce() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try refuseEvents("local_start_decided", b.home)
      #expect(try b.answer(card).ok)

      let b = try b.relaunched()

      #expect(waitUntil(seconds: 10) { waiting(b) == [card] })
      try expectClaimed(card, b)
      try allowEvents(b.home)
      storeDecisions(b)
      storeDecisions(b)
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["approved"])
      try b.expectStatus(card, "approved")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aDecisionOfARemovedSessionStopsWaiting() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try refuseEvents("local_start_decided", b.home)
      #expect(try b.answer(card).ok)
      try b.service.queue.sync { try b.service.forgetSession("m1", resolving: []) }
      try allowEvents(b.home)

      storeDecisions(b)

      #expect(waiting(b).isEmpty)
      #expect(try b.decisions(card).isEmpty)
      #expect(try b.made().count == 1)
    }
  }

  /// An expiry that only memory holds would leave no event for the host's wait, and the card would open again after a
  /// restart.
  @Test(.timeLimit(.minutes(1)))
  func anExpiryThatTheStoreRefusesLeavesTheCardOpen() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try refuseEvents("local_start_decided", b.home)

      b.service.queue.sync { b.service.expireLocalStarts(now: .max) }
      b.service.queue.sync { b.service.expireLocalStarts(now: .max) }

      try b.expectOpen(card)
      try b.expectStatus(card, "pending")
      #expect(b.service.queue.sync { b.service.unstoredExpiries } == [Int64(card)])
      #expect(waiting(b).isEmpty)
      try allowEvents(b.home)
      b.service.queue.sync { b.service.expireLocalStarts(now: .max) }
      #expect(try b.cards().isEmpty)
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["expired"])
      try b.expectStatus(card, "expired")
      #expect(try b.ask("robin/m2", from: "m2").error?.contains("10 minutes") == true)
    }
  }

  /// A refused expiry waits in no list. A later tick would otherwise store it for a card that the user answered, or
  /// that is no longer due after the clock went back.
  @Test(.timeLimit(.minutes(1)), arguments: ["allow", "deny"])
  func anAnswerToACardWhoseExpiryWasRefusedIsItsOneDecision(_ behavior: String) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try refuseEvents("local_start_decided", b.home)
      b.service.queue.sync { b.service.expireLocalStarts(now: .max) }
      try allowEvents(b.home)
      b.service.tick()
      try b.expectOpen(card)

      #expect(try b.answer(card, behavior).ok)
      b.service.tick()

      let decision = behavior == "allow" ? "approved" : "denied"
      #expect(try b.decisions(card).map { $0.data["decision"] } == [.string(decision)])
      try b.expectStatus(card, decision)
    }
  }

  // MARK: A start that fails after the session exists

  /// claude never started, and the session stays for the user. A failure would let the host ask for a second one.
  @Test(.timeLimit(.minutes(1)), arguments: [Pane.shell, .claude])
  func aStartWhoseSessionExistsIsApprovedWithItsError(pane: Pane) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      b.git.failStarts(of: pane)

      let answer = try b.answer(card)

      let made = try b.made()
      #expect(made.count == 1)
      #expect(!answer.ok)
      #expect(made.first.map { answer.error?.contains($0.id) == true } == true, "\(answer)")
      let decided = try b.decisions(card)
      #expect(decided.map { $0.data["decision"] } == ["approved"])
      b.expectError(decided.first)
      try b.expectStatus(card, "approved")
    }
  }
}

/// What changes on this Mac between the ask and the allow.
@Suite struct LocalStartChangeTests {
  // MARK: Changes that the start ignores

  private enum Ignored: String, CaseIterable, CustomTestStringConvertible {
    case activeAccount, autoModeTurnedOff, modelInTheConfig, movedBase, deletedBase, movedOriginHead
    case branchOnTheRemote, remoteThatDoesNotAnswer, nameOfTheCaller, claudeArgsOfAManualStart

    var mode: [String: JSON] { self == .claudeArgsOfAManualStart ? ["autoMode": false] : [:] }

    func make(_ b: LocalStartBench) throws -> LocalStartBench {
      switch self {
      case .activeAccount:
        let other = "\(b.root)/other-account"
        try makeClaudeAccount(other)
        b.service.queue.sync { b.service.chosenAccount = ClaudeAccount(folder: other) }
        try #require(b.service.queue.sync { b.service.activeAccount.folder } != b.account)
      case .autoModeTurnedOff: b.service.queue.sync { b.service.defaultAutoMode = false }
      case .modelInTheConfig: return try b.relaunched(["model": "zq-other-model"])
      case .movedBase: try git(b.repo, "update-ref", "refs/remotes/origin/release", "refs/remotes/origin/main")
      case .deletedBase: try git(b.repo, "update-ref", "-d", "refs/remotes/origin/release")
      case .movedOriginHead: try git(b.repo, "remote", "set-head", "origin", "--delete")
      case .branchOnTheRemote:
        try git("\(b.repo)/.git/origin.git", "update-ref", "refs/heads/robin/new", "refs/heads/main")
      case .remoteThatDoesNotAnswer: try git(b.repo, "remote", "set-url", "origin", "\(b.root)/gone.git")
      case .nameOfTheCaller:
        b.service.queue.sync { b.service.entries["m1"]!.session.name = "another name" }
      case .claudeArgsOfAManualStart: return try b.relaunched(["claudeArgs": ["--zq-other-arg"]])
      }
      return b
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Ignored.allCases)
  private func theStartUsesTheStoredValue(change: Ignored) throws {
    try withAnswerBench { b in
      let card = try b.opened("robin/new", ["base": "origin/release"].merging(change.mode) { $1 })
      let shown = try b.proposal()
      let b = try change.make(b)

      let answer = try b.answer(card)

      #expect(answer.ok, "\(answer.error ?? "")")
      let made = try b.expectStarted(shown, card)
      #expect(!(try b.launcher(made.id).contains("zq-other")))
    }
  }

  // MARK: Changes that fail the start

  private enum Refused: String, CaseIterable, CustomTestStringConvertible {
    case localBranch, branchInAnotherCase, tagOfThatName, branchInsideIt, branchThatHoldsIt
    case worktreeFolder, emptyWorktreeFolder, worktreeOnAnotherBranch
    case checkoutInTheConfig, missingCheckout, checkoutOfAnotherRepository, worktreeRoot
    case accountListedAsCodex, accountWithoutALogin, missingAccount
    case otherClaudeArgs, moreClaudeArgs, noClaudeArgs, claudeArgsOfAPlanStart

    var mode: [String: JSON] { self == .claudeArgsOfAPlanStart ? ["planMode": true] : [:] }

    func make(_ b: LocalStartBench) throws -> LocalStartBench {
      let files = FileManager.default
      let folder = "\(b.trees)/widgets/robin/new"
      switch self {
      case .localBranch: try git(b.repo, "branch", "robin/new")
      case .branchInAnotherCase: try git(b.repo, "branch", "Robin/New")
      case .tagOfThatName: try git(b.repo, "tag", "robin/new")
      case .branchInsideIt: try git(b.repo, "branch", "robin/new/x")
      case .branchThatHoldsIt: try git(b.repo, "branch", "robin")
      case .worktreeFolder:
        try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try "not committed".write(toFile: "\(folder)/draft.txt", atomically: true, encoding: .utf8)
      case .emptyWorktreeFolder: try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
      case .worktreeOnAnotherBranch: try git(b.repo, "worktree", "add", "-q", "-b", "another", folder)
      case .checkoutInTheConfig:
        try files.copyItem(atPath: b.repo, toPath: "\(b.root)/moved/widgets", makingFolders: true)
        return try b.relaunched(["repos": ["acme/widgets": .string("\(b.root)/moved/widgets")]])
      case .missingCheckout: try files.moveItem(atPath: b.repo, toPath: "\(b.root)/gone")
      case .checkoutOfAnotherRepository:
        try git(b.repo, "remote", "set-url", "--push", "origin", "https://github.com/acme/other.git")
      case .worktreeRoot: return try b.relaunched(["worktreeRoot": .string("\(b.root)/other-trees")])
      case .accountListedAsCodex: return try b.relaunched(["codexHomes": [.string(b.account)]])
      case .accountWithoutALogin: try files.removeItem(atPath: "\(b.account)/.claude.json")
      case .missingAccount: try files.removeItem(atPath: b.account)
      case .otherClaudeArgs, .claudeArgsOfAPlanStart:
        return try b.relaunched(["claudeArgs": ["--dangerously-skip-permissions"]])
      case .moreClaudeArgs: return try b.relaunched(["claudeArgs": ["--zq-claude-arg", "--zq-other-arg"]])
      case .noClaudeArgs: return try b.relaunched(["claudeArgs": []])
      }
      return b
    }
  }

  /// The user allowed what the card showed, and this Mac can no longer start that.
  @Test(.timeLimit(.minutes(1)), arguments: Refused.allCases)
  private func theStartFailsAndMakesNothing(change: Refused) throws {
    try withAnswerBench { b in
      let card = try b.opened("robin/new", change.mode)
      let b = try change.make(b)
      let before = change == .missingCheckout ? [] : try b.untouched()

      let answer = try b.answer(card)

      #expect(!answer.ok)
      #expect(try b.made().isEmpty)
      #expect(b.git.paneStarts.isEmpty)
      if change != .missingCheckout { #expect(try b.untouched() == before) }
      #expect(!FileManager.default.fileExists(atPath: "\(b.root)/other-trees"))
      let decided = try b.decisions(card)
      #expect(decided.map { $0.data["decision"] } == ["failed"])
      b.expectError(decided.first)
      #expect(try b.cards().isEmpty)
      try b.expectStatus(card, "failed")
    }
  }

  // MARK: The base commit

  /// `git gc` can remove a commit that no ref names.
  @Test(.timeLimit(.minutes(1)))
  func aBaseCommitThatIsGoneFailsTheStart() throws {
    try withAnswerBench { b in
      let commit = try git(b.repo, "commit-tree", "-m", "no ref names it", "main^{tree}")
      let card = try b.opened("robin/new", ["base": .string(commit)])
      try FileManager.default.removeItem(atPath: looseObject(commit, in: "\(b.repo)/.git"))
      let before = try b.untouched()

      let answer = try b.answer(card)

      #expect(!answer.ok)
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["failed"])
      #expect(try b.untouched() == before)
      #expect(b.git.paneStarts.isEmpty)
    }
  }

  /// git fetches a commit that a partial clone lacks, so the start could otherwise run on what the remote answers now.
  @Test(.timeLimit(.minutes(1)))
  func aBaseCommitThatAPartialCloneLostIsNotFetched() throws {
    try withAnswerBench { b in
      let upstream = try b.usePartialClone()
      let gitFolder = "\(b.repo)/.git"
      let commit = try git(upstream, "commit-tree", "-m", "no ref names it", "main^{tree}")
      let object = looseObject(commit, in: gitFolder)
      try FileManager.default.createDirectory(
        atPath: (object as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try FileManager.default.copyItem(atPath: looseObject(commit, in: "\(upstream)/.git"), toPath: object)
      let card = try b.opened("robin/new", ["base": .string(commit)])
      try FileManager.default.removeItem(atPath: object)
      let before = try fileContents(gitFolder)

      let answer = try b.answer(card)

      #expect(!answer.ok)
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["failed"])
      #expect(try fileContents(gitFolder) == before)
      #expect(try b.made().isEmpty)
      #expect(try git(b.repo, "rev-parse", "\(commit)^{commit}") == commit)
      #expect(try fileContents(gitFolder) != before, "plain git can't fetch the commit, so this shows nothing")
    }
  }

  private func looseObject(_ id: String, in gitFolder: String) -> String {
    "\(gitFolder)/objects/\(id.prefix(2))/\(id.dropFirst(2))"
  }
}

extension FileManager {
  fileprivate func copyItem(atPath from: String, toPath to: String, makingFolders: Bool) throws {
    try createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: makingFolders)
    try copyItem(atPath: from, toPath: to)
  }
}

/// One approval makes at most one session.
@Suite struct LocalStartOnceTests {
  /// Runs `body` while the app's allow waits in `git worktree add`, then lets the start end and returns its answer.
  private func duringTheStart(
    _ b: LocalStartBench, _ card: Int, by way: Way = .answer, _ body: () throws -> Void
  ) throws -> Response {
    let gate = Gate()
    defer { gate.open() }
    b.git.onGit("worktree", "add") { try gate.pass() }
    let request = try b.request(card, "allow", by: way)
    let service = b.service
    let first = Worker { service.handleOnLargeStack(request, caller: testProcessAsApp) }
    try gate.waitForEntry()
    try body()
    #expect(!first.isDone, "the start ended before the test let it")
    gate.open()
    return try first.get(within: 30)
  }

  @Test(.timeLimit(.minutes(1)), arguments: Way.allCases, Way.allCases)
  fileprivate func anotherAnswerDuringTheStartIsRefused(way: Way, second: Way) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      // The Inbox item can be gone during the start, and the app then still holds the request.
      let requests = try ["allow", "deny"].map { try b.request(card, $0, by: second) }

      let answer = try duringTheStart(b, card, by: way) {
        let events = try b.events()
        for request in requests {
          let service = b.service
          let late = try bounded { service.handleOnLargeStack(request, caller: testProcessAsApp) }

          #expect(!late.ok, "\(late)")
        }
        #expect(try b.events() == events)
      }

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(try b.events("local_start_claimed").count == 1)
      try b.expectStarted(shown, card)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anExpiryDuringTheStartChangesNothing() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()

      let answer = try duringTheStart(b, card) {
        b.service.queue.sync { b.service.expireLocalStarts(now: .max) }
        #expect(try b.decisions(card).isEmpty)
        try b.expectStatus(card, "pending")
      }

      #expect(answer.ok, "\(answer.error ?? "")")
      try b.expectStarted(shown, card)
    }
  }

  /// git can take minutes, and the start must not hold the state queue for that time.
  @Test(.timeLimit(.minutes(1)))
  func sbdAnswersOtherRequestsDuringTheStart() throws {
    try withAnswerBench { b in
      let card = try b.opened()

      let answer = try duringTheStart(b, card) {
        let service = b.service
        let read = try bounded { service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"])) }
        #expect(read.ok, "\(read.error ?? "")")
      }

      #expect(answer.ok, "\(answer.error ?? "")")
    }
  }

  /// The user allowed the session, so it stays without the session that asked for it.
  @Test(.timeLimit(.minutes(1)))
  func theNewSessionStaysWhenTheCallerGoesDuringTheStart() throws {
    try withAnswerBench { b in
      let card = try b.opened()

      _ = try duringTheStart(b, card) {
        let service = b.service
        try onQueue(service) { try service.forgetSession("m1", resolving: []) }
      }

      let made = try b.made()
      #expect(made.count == 1)
      #expect(try made.first.map { try b.launches($0.id).count } == 1)
      #expect(b.service.queue.sync { b.service.entries["m1"] } == nil)
    }
  }

  /// Sends the requests at the same time, and returns their answers in the same order.
  private func answersAtOnce(_ requests: [Request], _ b: LocalStartBench) throws -> [Response] {
    let service = b.service
    let workers = requests.map { request in
      Worker { service.handleOnLargeStack(request, caller: testProcessAsApp) }
    }
    return try workers.map { try $0.get(within: 40) }
  }

  @Test(.timeLimit(.minutes(1)))
  func manyAllowsAtOnceMakeOneSession() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      let requests = try (0..<8).map { try b.request(card, "allow", by: $0.isMultiple(of: 2) ? .answer : .choose) }

      let answers = try answersAtOnce(requests, b)

      #expect(answers.count { $0.ok } == 1, "\(answers.map { $0.error ?? "ok" })")
      #expect(try b.events("local_start_claimed").count == 1)
      try b.expectStarted(shown, card)
    }
  }

  /// Both cards showed a new branch, so the second start can't share the first one's worktree.
  @Test(.timeLimit(.minutes(1)))
  func twoCardsForOneBranchStartOneSession() throws {
    try withAnswerBench { b in
      let cards = try [("m1", b.opened()), ("m2", b.opened(from: "m2"))]
      let requests = try cards.map { try b.request($1, "allow", by: .answer, session: $0) }

      let answers = try answersAtOnce(requests, b)

      #expect(answers.count { $0.ok } == 1, "\(answers.map { $0.error ?? "ok" })")
      for ((_, card), answer) in zip(cards, answers) {
        #expect(try b.decisions(card).map { $0.data["decision"] } == [answer.ok ? "approved" : "failed"])
      }
      let made = try #require(try b.made().first)
      #expect(try b.made().count == 1)
      #expect(try git(made.cwd, "branch", "--show-current") == "robin/new")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anAllowBesideADenyGivesOneDecision() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let requests = try ["allow", "deny"].map { try b.request(card, $0, by: .answer) }

      let answers = try answersAtOnce(requests, b)

      #expect(answers.count { $0.ok } == 1, "\(answers.map { $0.error ?? "ok" })")
      let allowed = answers[0].ok
      #expect(try b.decisions(card).map { $0.data["decision"] } == [allowed ? "approved" : "denied"])
      #expect(try b.made().count == (allowed ? 1 : 0))
    }
  }

  // MARK: Ids that a host picks

  private enum HostsId: String, CaseIterable, CustomTestStringConvertible {
    case cardId, startId

    /// Puts a session on mini whose `new` carried the id.
    func add(to b: LocalStartBench, _ card: Int) throws {
      var args = try #require(try b.proposal().newSession())
      let id = self == .cardId ? String(card) : try #require(args.requestId)
      args.host = "mini"
      var s = localStartCaller("m4", "mini")
      s.startRequest = Box(try StartRequest(id: id, of: args))
      try b.service.store.save(s)
      b.service.queue.sync { b.service.entries["m4"] = Service.Entry(session: s) }
    }
  }

  /// A host picks the `requestId` of its own sessions, so one of those could otherwise stand for the approved start.
  @Test(.timeLimit(.minutes(1)), arguments: HostsId.allCases)
  private func aSessionOnTheHostWithTheIdIsNotTheStart(id: HostsId) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      try id.add(to: b, card)

      let answer = try b.answer(card)

      #expect(answer.ok, "\(answer.error ?? "")")
      try b.expectStarted(shown, card)
    }
  }

  /// A `new` of a session on mini with the id of the approved start. It waits for mini, whose link is down.
  private func startOnTheHost(_ b: LocalStartBench, _ id: String) -> Worker<SessionSummary> {
    nonisolated(unsafe) let service = b.service
    let args = NewSession(path: "/srv/repo", branch: "robin/host", prompt: "go", host: "mini", requestId: id)
    return Worker { try onLargeStack { try service.startOnce(args, origin: .remote(mini), promptBy: .you) } }
  }

  /// The entry of `startsRunning` is what a `new` of mini has there until it ends.
  @Test(.timeLimit(.minutes(1)))
  func aStartOfTheHostThatRunsWithTheIdDoesNotHoldUpTheApproval() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      let key = Service.StartKey(id: try #require(shown.mac?.requestId), approved: false)
      let hosts = DispatchGroup()
      hosts.enter()
      defer { hosts.leave() }
      b.service.queue.sync { b.service.startsRunning[key] = hosts }
      let request = try b.request(card, "allow", by: .answer)
      let service = b.service

      let answer = try Worker { service.handleOnLargeStack(request, caller: testProcessAsApp) }.get(within: 40)

      #expect(answer.ok, "\(answer.error ?? "")")
      try b.expectStarted(shown, card)
      #expect(service.queue.sync { service.startsRunning[key] } === hosts)
    }
  }

  /// The host would otherwise learn when the approved start ends, or get its session.
  @Test(.timeLimit(.minutes(1)))
  func aStartOfTheHostWithTheIdDoesNotWaitForTheApproval() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      let id = try #require(shown.mac?.requestId)

      let answer = try duringTheStart(b, card) {
        let host = startOnTheHost(b, id)
        #expect(throws: APIError.self) { try host.get(within: 10) }
      }

      #expect(answer.ok, "\(answer.error ?? "")")
      try b.expectStarted(shown, card)
    }
  }

  /// The host's session must not turn a start that failed into an approved one.
  @Test(.timeLimit(.minutes(1)))
  func aFailedStartIsNotApprovedByASessionOnTheHostWithTheId() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try HostsId.startId.add(to: b, card)
      try git(b.repo, "branch", "robin/new")

      let answer = try b.answer(card)

      #expect(!answer.ok)
      #expect(try b.decisions(card).map { $0.data["decision"] } == ["failed"])
      #expect(try b.made().isEmpty)
    }
  }

  /// The rechecks pass here, so the start itself fails.
  @Test(.timeLimit(.minutes(1)))
  func aStartThatSavedNoSessionDoesNotNameTheHostsSession() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try HostsId.startId.add(to: b, card)
      try refuseSessionSaves(b.home)

      let answer = try b.answer(card)

      #expect(!answer.ok)
      #expect(answer.error?.contains("m4") == false, "\(answer)")
      let decided = try b.decisions(card)
      #expect(decided.map { $0.data["decision"] } == ["failed"])
      #expect(decided.first?.data["error"]?.string?.contains("m4") == false, "\(decided)")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: HostsId.allCases)
  private func aSessionOnTheHostWithTheIdIsNotRecoveredAsTheStart(id: HostsId) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      try id.add(to: b, card)
      b.claim(card)

      let b = try b.relaunched()

      #expect(try b.recovered(card).data["decision"] == "failed")
      #expect(try b.made().isEmpty)
      #expect(b.git.paneStarts.isEmpty)
    }
  }
}

/// sbd stops between the user's allow and the card's decision, and starts again.
@Suite struct LocalStartRecoveryTests {
  @Test(.timeLimit(.minutes(1)))
  func aClaimWithNoSessionFailsAndStartsNothing() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let before = try b.untouched()
      b.claim(card)

      let b = try b.relaunched()

      let decided = try b.recovered(card)
      #expect(decided.data["decision"] == "failed")
      b.expectError(decided)
      #expect(try b.made().isEmpty)
      #expect(b.git.paneStarts.isEmpty)
      #expect(try b.untouched() == before)
      #expect(try b.cards().isEmpty)
      try b.expectStatus(card, "failed")
    }
  }

  /// sbd can't show that the start made them, so it deletes neither.
  @Test(.timeLimit(.minutes(1)))
  func aClaimWithOnlyAWorktreeFailsAndLeavesTheWorktree() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let mac = try #require(try b.proposal().mac)
      b.claim(card)
      try git(b.repo, "worktree", "add", "-q", "-b", "robin/new", mac.worktree, mac.baseCommit)
      let before = try b.untouched()

      let b = try b.relaunched()

      let decided = try b.recovered(card)
      #expect(decided.data["decision"] == "failed")
      b.expectError(decided)
      #expect(try b.untouched() == before)
      #expect(b.git.paneStarts.isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [Pane.shell, .claude])
  func aSavedSessionWhoseClaudeNeverStartedGetsItOnce(failed: Pane) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      b.git.failStarts(of: failed)
      try b.startWithoutDecision(card)
      let saved = try #require(try b.made().first)
      try #require(!saved.started)
      b.git.failStarts(of: nil)

      let b = try b.relaunched()

      #expect(try b.recovered(card).data["decision"] == "approved")
      #expect(try b.expectStarted(shown, card).id == saved.id)
      try b.expectStatus(card, "approved")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aClaimWithoutAPlanFails() throws {
    try withAnswerBench { b in
      let card = try b.openedCopy { $0.mac = nil }
      b.claim(card, on: "m2")

      let b = try b.relaunched()

      let decided = try b.recovered(card)
      #expect(decided.data["decision"] == "failed")
      b.expectError(decided)
      #expect(try b.made().isEmpty)
    }
  }

  /// The user can remove the session while the recovery runs. A restart is no approval of another one.
  @Test(.timeLimit(.minutes(1)))
  func aSessionRemovedDuringTheRecoveryIsNotMadeAgain() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      b.git.failStarts(of: .claude)
      try b.startWithoutDecision(card)
      let saved = try #require(try b.made().first).id
      b.git.failStarts(of: nil)
      let starts = b.git.paneStarts.count
      let args = try #require(try b.proposal().newSession())
      nonisolated(unsafe) let service = b.service
      try onQueue(service) { try service.forgetSession(saved, resolving: []) }

      try onLargeStack {
        try service.finishStart(saved, args, promptBy: Service.PromptAuthor(by: .claude, from: "m1"))
      }

      #expect(try b.made().isEmpty)
      #expect(b.git.paneStarts.count == starts)
      let b = try b.relaunched()
      #expect(try b.recovered(card).data["decision"] == "failed")
      #expect(try b.made().isEmpty)
    }
  }

  /// The recovery found the session, and the user removes it while the recovery reads this Mac's panes.
  @Test(.timeLimit(.minutes(1)))
  func aSessionRemovedWhileTheRecoveryRunsFails() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      b.git.failStarts(of: .claude)
      try b.startWithoutDecision(card)
      let saved = try #require(try b.made().first).id
      b.git.failStarts(of: nil)
      let starts = b.git.paneStarts.count
      let b = try b.restarted()
      nonisolated(unsafe) let service = b.service
      b.git.onNextPaneRead { try onQueue(service) { try service.forgetSession(saved, resolving: []) } }

      service.queue.sync { service.recoverLocalStarts() }

      let decided = try b.recovered(card)
      #expect(decided.data["decision"] == "failed")
      #expect(decided.data["session"] == nil)
      b.expectError(decided)
      #expect(try b.made().isEmpty)
      #expect(b.git.paneStarts.count == starts)
      try b.expectStatus(card, "failed")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStartedSessionIsApprovedAndNotStartedAgain() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      try b.startWithoutDecision(card)
      let saved = try #require(try b.made().first)
      try #require(saved.started)
      let starts = b.git.paneStarts.count

      let b = try b.relaunched()

      #expect(try b.recovered(card).data["decision"] == "approved")
      #expect(b.git.paneStarts.count == starts)
      #expect(try b.expectStarted(shown, card).id == saved.id)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSecondRestartChangesNothing() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let shown = try b.proposal()
      try b.startWithoutDecision(card)
      let once = try b.relaunched()
      _ = try once.recovered(card)

      // The claimed card of m2 shows when the recovery of this start ran.
      let other = try once.opened("robin/m2", from: "m2")
      once.claim(other, on: "m2")
      let twice = try once.relaunched()
      _ = try twice.recovered(other)

      try twice.expectStarted(shown, card)
    }
  }

  private enum Invalid: String, CaseIterable, CustomTestStringConvertible {
    case otherClaudeArgs, accountListedAsCodex, accountWithoutALogin

    func relaunch(_ b: LocalStartBench) throws -> LocalStartBench {
      switch self {
      case .otherClaudeArgs: return try b.relaunched(["claudeArgs": ["--dangerously-skip-permissions"]])
      case .accountListedAsCodex: return try b.relaunched(["codexHomes": [.string(b.account)]])
      case .accountWithoutALogin:
        try FileManager.default.removeItem(atPath: "\(b.account)/.claude.json")
        return try b.relaunched()
      }
    }
  }

  /// The session exists, so the decision is `approved`, but its claude would not run as the card showed.
  @Test(.timeLimit(.minutes(1)), arguments: Invalid.allCases)
  private func aSavedSessionIsNotLaunchedWithOtherSettings(change: Invalid) throws {
    try withAnswerBench { b in
      let card = try b.opened()
      b.git.failStarts(of: .claude)
      try b.startWithoutDecision(card)
      let saved = try #require(try b.made().first)
      b.git.failStarts(of: nil)
      let starts = b.git.paneStarts.count

      let b = try change.relaunch(b)

      let decided = try b.recovered(card)
      #expect(decided.data["decision"] == "approved")
      b.expectError(decided)
      #expect(b.git.paneStarts.count == starts)
      #expect(try b.launches(saved.id).isEmpty)
      #expect(try b.made().map(\.id) == [saved.id])
    }
  }

  /// A restart is no approval. The claimed card of m2 shows when the recovery ran.
  @Test(.timeLimit(.minutes(1)))
  func anUnansweredCardStaysOpenAfterARestart() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      let claimed = try b.opened("robin/m2", from: "m2")
      b.claim(claimed, on: "m2")

      let b = try b.relaunched()

      _ = try b.recovered(claimed)
      try b.expectOpen(card)
      #expect(try b.made().isEmpty)
      try b.expectAllowWorks(card)
    }
  }

  /// A claimed card never expires, so only the recovery frees its place among the host's three.
  @Test(.timeLimit(.minutes(1)))
  func aRecoveredCardFreesItsSessionToAskAgain() throws {
    try withAnswerBench { b in
      let card = try b.opened()
      b.claim(card)
      let b = try b.relaunched()
      _ = try b.recovered(card)

      _ = try b.opened("robin/second")
    }
  }
}
