import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// Where a message to a session with a summary card comes from, and whether it answers the card.
enum CardMessage: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case ownOption, ownOptionFromClaude, slashOption, slashOptionOnThePhone, replyOption, replyOptionWithASlash
  case ownOptionWithARulesText
  case ruleOption, reviewThreadOption
  case typedInTheInbox, typedSlashCommand, typedLogin
  case boardMerge, withoutARef

  var answers: Bool {
    switch self {
    case .ownOption, .ownOptionFromClaude, .slashOption, .slashOptionOnThePhone, .replyOption, .replyOptionWithASlash,
      .ownOptionWithARulesText, .typedInTheInbox:
      true
    case .ruleOption, .reviewThreadOption, .typedSlashCommand, .typedLogin, .boardMerge, .withoutARef: false
    }
  }

  /// A card of a blocked claude shows no option of a PR rule and no review thread option.
  var worksWithoutABox: Bool { self != .ruleOption && self != .reviewThreadOption }

  var testDescription: String { rawValue }
}

/// A message to a session whose own summary card gives its item (#1084).
@Suite struct AnsweredSummaryCardServiceTests {
  static let mergeMain = Attention.mergeBaseMessage(base: "main")

  static func card(_ message: CardMessage) -> JSON {
    var options: [JSON] = [
      ["label": "Ship it", "action": "send", "message": "ship it"], ["label": "Tell it", "action": "reply"],
      ["label": "Compact it", "action": "send", "message": "/compact"],
    ]
    if message == .ownOptionWithARulesText {
      options.append(["label": "Do the merge", "action": "send", "message": .string(mergeMain)])
    }
    return ["summary": "It asks which way to go.", "options": .array(options)]
  }

  /// A PR that conflicts with main, or one that is ready to merge with an open review thread.
  static func pr(_ message: CardMessage) throws -> PullRequest {
    let threads = message == .reviewThreadOption
    var pr = PullRequest(
      id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", head: "feature",
      headSha: "abc123", mergeable: threads ? .mergeable : .conflicting,
      reviewDecision: threads ? .approved : nil,
      verdicts: threads ? [Review(author: "ann", state: "APPROVED", commit: "abc123")] : [],
      checks: "SUCCESS", reviewRequests: [], trunkConfig: false, reviewDecisionRead: true, mergeQueue: false)
    pr.codeOwnerRequests = []
    let thread: JSON = [
      "rootId": 7, "url": "https://github.com/acme/widgets/pull/42#discussion_r7", "path": "a.swift", "line": 3,
      "outdated": false, "author": "ann", "excerpt": "Why?", "replied": false,
    ]
    pr.mergeDetails = MergeDetails(
      threads: 1, threadsRead: 1, openThreads: 1,
      threadDetails: [try JSONCoding.convert(thread, to: MergeDetails.ThreadDetail.self)])
    return pr
  }

  /// Runs `body` with the item of a session's summary card. The session pauses when its turn ends, so sbd queues each
  /// message.
  static func withCard(_ message: CardMessage = .ownOption, _ body: (Service, TriageItem) throws -> Void) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let events = [
        event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, 2, "Pushed."),
        event("pr", 3, ["pr": try JSON(encoding: pr(message)), "comments": []]),
      ]
      service.queue.sync { for e in events { service.entries["s1"]?.facts.apply(e) } }
      let set = service.handleOnLargeStack(Request(op: "summary-set", args: ["session": "s1", "card": card(message)]))
      try #require(set.ok, "\(set.error ?? "")")
      service.queue.sync { service.entries["s1"]?.session.atTurnEnd = Box(.pause(pauseOf(), requested: 1_000)) }
      try body(service, try service.shownItem("s1"))
    }
  }

  static func choose(
    _ service: Service, _ item: TriageItem, option: String = "Ship it", _ extra: [String: JSON] = [:],
    caller: Caller = .inProcess
  ) throws -> Response {
    let i = try #require(item.options.firstIndex { $0.label == option }, "\(item.options.map(\.label))")
    var args: [String: JSON] = [
      "session": "s1", "ref": .string(item.ref), "option": .string(String(i + 1)), "label": .string(option),
      "action": .string(item.options[i].action.rawValue),
    ]
    args["message"] = item.options[i].sentText.map(JSON.string)
    return service.handleOnLargeStack(
      Request(op: "choose", args: .object(args.merging(extra) { $1 })), caller: caller)
  }

  static func send(_ service: Service, _ text: String, _ extra: [String: JSON]) -> Response {
    let args: [String: JSON] = ["session": "s1", "text": .string(text)]
    return service.handleOnLargeStack(Request(op: "send", args: .object(args.merging(extra) { $1 })))
  }

  static func deliver(_ message: CardMessage, _ service: Service, _ item: TriageItem) throws -> Response {
    let ref = JSON.string(item.ref)
    return switch message {
    case .ownOption: try choose(service, item)
    case .ownOptionFromClaude: try choose(service, item, ["insideClaude": true])
    case .slashOption: try choose(service, item, option: "Compact it")
    case .slashOptionOnThePhone:
      try choose(service, item, option: "Compact it", caller: .web(device: "phone-1"))
    case .replyOption: try choose(service, item, option: "Tell it", ["text": "not yet"])
    case .replyOptionWithASlash: try choose(service, item, option: "Tell it", ["text": "/compact"])
    case .ownOptionWithARulesText: try choose(service, item, option: "Do the merge")
    case .ruleOption: try choose(service, item, option: "Merge main")
    case .reviewThreadOption: try choose(service, item, option: "Evaluate review comments")
    case .typedInTheInbox: send(service, "ship it tomorrow", ["ref": ref, "via": "inbox"])
    case .typedSlashCommand: send(service, "/compact", ["ref": ref, "via": "inbox"])
    case .typedLogin: send(service, "/login", ["ref": ref, "via": "inbox"])
    case .boardMerge: send(service, mergeMain, ["ref": ref, "via": "field"])
    case .withoutARef: send(service, "hello", [:])
    }
  }

  static func sent(_ service: Service) throws -> [Event] { try service.store.events(session: "s1", kinds: ["sent"]) }

  static func expect(_ message: CardMessage, _ service: Service, _ item: TriageItem) throws {
    #expect(try sent(service).map { $0.data["answers"]?.string } == [message.answers ? item.ref : nil])
    let now = try service.shownItem("s1")
    #expect(now.source == (message.answers ? .rule : .session))
    #expect((now.ref == item.ref) == !message.answers)
  }

  @Test(arguments: CardMessage.allCases)
  func onlyAnAnswerRetiresTheCard(_ message: CardMessage) throws {
    try Self.withCard(message) { service, item in
      let response = try Self.deliver(message, service, item)
      try #require(response.ok, "\(response.error ?? "")")
      setPromptBox(service, shown: false)

      try Self.expect(message, service, item)
    }
  }

  @Test(arguments: CardMessage.allCases.filter(\.worksWithoutABox))
  func onlyAnAnswerRetiresTheCardOnceTheBoxIsMissing(_ message: CardMessage) throws {
    try Self.withCard(message) { service, item in
      setPromptBox(service, shown: false)
      let response = try Self.deliver(message, service, try service.shownItem("s1"))
      try #require(response.ok, "\(response.error ?? "")")

      try Self.expect(message, service, item)
    }
  }

  @Test func aSecondChoiceOnAnAnsweredCardIsRefused() throws {
    try Self.withCard { service, item in
      try #require(try Self.choose(service, item).ok)
      setPromptBox(service, shown: false)

      #expect(try !Self.choose(service, item).ok)
      #expect(try Self.sent(service).count == 1)
    }
  }

  /// What happens after `choose` checks a choice and before sbd sends it.
  enum Change: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case nothing, answered, newCard, permissionPrompt

    var testDescription: String { rawValue }
  }

  @Test(arguments: Change.allCases)
  func aChoiceIsSentOnlyWhileItsCardGivesTheItem(_ change: Change) throws {
    try Self.withCard { service, item in
      let chosen: [String: JSON] = ["ref": .string(item.ref), "via": "option", "answersCard": true]
      switch change {
      case .nothing: break
      case .answered:
        setPromptBox(service, shown: false)
        try #require(Self.send(service, "ship it", chosen).ok)
      case .newCard:
        let card: JSON = [
          "summary": "It asks something else.", "options": [["label": "Go", "action": "send", "message": "go"]],
        ]
        try #require(service.handleOnLargeStack(Request(op: "summary-set", args: ["session": "s1", "card": card])).ok)
      case .permissionPrompt:
        service.queue.sync {
          service.entries["s1"]?.facts.apply(
            event("PermissionRequest", 5, ["tool_name": "Bash", "tool_input": ["command": "ls"]]))
        }
      }
      let before = try Self.sent(service).count
      if change != .nothing { try #require(try service.shownItem("s1").ref != item.ref) }

      let response = Self.send(service, "ship it", chosen)

      #expect(response.ok == (change == .nothing), "\(response.error ?? "")")
      if change != .nothing {
        #expect(response.error?.contains("new item since you looked") == true, "\(response.error ?? "sent")")
      }
      #expect(try Self.sent(service).count == before + (change == .nothing ? 1 : 0))
    }
  }

  // MARK: A second answer while sbd holds the first (#1103)

  /// The session's end-of-turn pause holds the first answer, and sbd reports nothing about the prompt box.
  @Test(arguments: [CardMessage.ownOption, .ownOptionFromClaude, .slashOption, .slashOptionOnThePhone, .replyOption])
  func aSecondChoiceWhileSbdHoldsTheFirstIsRefused(_ second: CardMessage) throws {
    try Self.withCard { service, item in
      try #require(try Self.choose(service, item).ok)

      let response = try Self.deliver(second, service, try service.shownItem("s1"))

      #expect(!response.ok)
      #expect(response.error?.contains("already holds your answer") == true, "\(response.error ?? "sent")")
      #expect(try Self.sent(service).count == 1)
    }
  }

  @Test(arguments: [CardMessage.typedInTheInbox, .typedSlashCommand, .ruleOption, .reviewThreadOption, .boardMerge])
  func aMessageThatIsNoOptionOfTheCardStillGoes(_ second: CardMessage) throws {
    try Self.withCard(second) { service, item in
      try #require(try Self.choose(service, item).ok)

      let response = try Self.deliver(second, service, try service.shownItem("s1"))

      try #require(response.ok, "\(response.error ?? "")")
      #expect(try Self.sent(service).count == 2)
    }
  }

  /// The second request passed `choose` before the first one was sent.
  @Test func aChoiceThatWasCheckedBeforeTheFirstWasSentIsRefused() throws {
    try Self.withCard { service, item in
      let chosen: [String: JSON] = ["ref": .string(item.ref), "via": "option", "answersCard": true]
      try #require(Self.send(service, "ship it", chosen).ok)

      #expect(!Self.send(service, "ship it", chosen).ok)
      #expect(try Self.sent(service).count == 1)
    }
  }

  /// The question's prompt drops the session's own summary, and the ask keeps the card on screen.
  @Test func aSecondChoiceOnACardThatAQuestionKeepsIsRefused() throws {
    try Self.withCard { service, item in
      let question = "About decision 2: why not call it task?"
      let ask = DecisionAsk(
        ref: item.ref, number: 2, askId: "ask-1", text: "Why not call it task?", message: question,
        verdict: .init(state: .needsYou, reason: "Pick a way"), item: item)
      let asked = event("decision_asked", 5, try JSON(encoding: ask).object ?? [:])
      service.queue.sync {
        for e in [
          decisionsOpened(4, ref: item.ref), asked, event("UserPromptSubmit", 6, ["prompt": .string(question)]),
        ] {
          service.entries["s1"]?.facts.apply(e)
        }
      }
      try #require(service.queue.sync { service.entries["s1"]?.facts.ownSummaryRef } == nil)
      let kept = try service.shownItem("s1")
      try #require(kept.ref == item.ref && !kept.answerHeld)

      let first = try Self.choose(service, kept)
      try #require(first.ok, "\(first.error ?? "")")

      #expect(try service.shownItem("s1").answerHeld)
      #expect(try !Self.choose(service, kept).ok)
      #expect(try Self.sent(service).map { $0.data["answers"]?.string } == [item.ref])
    }
  }

  /// `/compact` starts no turn, so its card stays after Claude Code ran it.
  @Test(arguments: ["delivered", "delivery_unknown"])
  func theCardTakesAnAnswerAgainOnceSbdHoldsNone(_ end: String) throws {
    try Self.withCard { service, item in
      try #require(try Self.deliver(.slashOption, service, item).ok)
      service.queue.sync { _ = service.record("s1", end, ["text": "/compact"]) }

      #expect(try Self.choose(service, try service.shownItem("s1")).ok)
    }
  }

  // MARK: Every way to send after a first answer (#1103)

  /// Where the first answer to the card is when the second one comes.
  enum FirstAnswer: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// The session pauses when its turn ends, so the answer waits in the queue.
    case queued
    /// The answer launched claude, which refused the resume for Code Mode. The tick has not read the dead pane.
    case inARefusedLaunch
    /// The answer launched claude, and the dead pane shows no refusal.
    case passedToALaunch
    case none

    var held: Bool { self == .queued || self == .inARefusedLaunch }
    var testDescription: String { rawValue }
  }

  enum SecondAnswer: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case ownOption, listSubmit, listResend, typedInTheInbox

    var testDescription: String { rawValue }
  }

  static let refusedScreen =
    "This session was started in Code Mode (experimental), which is off, so it can't be resumed.\n\n"
    + Service.stoppedPaneMessage

  /// A stand-in for tmux that prints `screen` as the text of every pane and nothing else, so no pane runs claude.
  static func tmux(showing screen: String, in folder: String) throws -> String {
    let path = "\(folder)/tmux"
    try "#!/bin/sh\ncase \"$*\" in *capture-pane*) cat <<'END'\n\(screen)\nEND\n;; esac\n"
      .write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
  }

  static func decide(_ service: Service, _ op: String, _ extra: [String: JSON] = [:]) -> Response {
    let args: [String: JSON] = ["session": "s1", "by": "you"]
    return service.handleOnLargeStack(Request(op: op, args: .object(args.merging(extra) { $1 })))
  }

  /// The card has a decision list and an option of its own, so each way to answer it is open. The live cap of 0 queues
  /// each start, so the test launches no claude. The user completes a list on purpose, so its submit still goes.
  @Test(arguments: FirstAnswer.allCases, SecondAnswer.allCases)
  func onlyTheCardsOwnOptionIsRefusedWhileSbdHoldsAnAnswer(_ first: FirstAnswer, _ second: SecondAnswer) throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let screen = first == .inARefusedLaunch ? Self.refusedScreen : ""
    try withService(config: ["tmux": .string(try Self.tmux(showing: screen, in: folder))]) { service, _ in
      try service.addLive("s1", name: "s1")
      service.queue.sync {
        for e in [event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, 2, "Pushed.")] {
          service.entries["s1"]?.facts.apply(e)
        }
        service.liveCap = 0
      }
      let decisions = [1, 2].map {
        PendingDecision(
          number: $0, header: "D\($0)", question: "Which?", options: [.init(label: "A"), .init(label: "B")])
      }
      let card: JSON = [
        "summary": "It asks which way to go.", "decisions": try JSON(encoding: decisions),
        "options": [["label": "Ship it", "action": "send", "message": "ship it"]],
      ]
      let set = service.handleOnLargeStack(Request(op: "summary-set", args: ["session": "s1", "card": card]))
      try #require(set.ok, "\(set.error ?? "")")
      let item = try service.shownItem("s1")
      let ref = JSON.string(item.ref)

      switch second {
      case .listSubmit:
        for number in [1, 2] {
          let answered = Self.decide(
            service, "decision-answer", ["ref": ref, "number": .number(Double(number)), "options": ["A"]])
          try #require(answered.ok, "\(answered.error ?? "")")
        }
      case .listResend:
        service.queue.sync {
          service.record("s1", "decisions_submitted", ["message": "My decisions", "ref": ref, "delivery": "queued"])
          service.record("s1", "delivery_unknown", ["text": "My decisions"])
        }
      case .ownOption, .typedInTheInbox: break
      }
      switch first {
      case .queued, .none:
        service.queue.sync { service.entries["s1"]?.session.atTurnEnd = Box(.pause(pauseOf(), requested: 1_000)) }
        if first == .queued {
          let chosen = try Self.choose(service, item)
          try #require(chosen.ok, "\(chosen.error ?? "")")
        }
      case .inARefusedLaunch, .passedToALaunch:
        // What `deliver` and `startClaude` record for a choice that launches claude with its message.
        try service.queue.sync {
          let sent = try service.recordSent(
            "s1", "ship it", .resumed, by: .you, from: nil, extra: [Triage.answersKey: ref])
          service.record("s1", "resumed", ["prompt": "ship it", "trigger": .string(LaunchTrigger.send.rawValue)])
          service.entries["s1"]?.launchSent = sent.id
        }
      }
      try #require(try service.shownItem("s1").ref == item.ref)
      let before = try Self.sent(service).count

      let response =
        switch second {
        case .ownOption: try Self.choose(service, item)
        case .listSubmit: Self.decide(service, "decision-submit")
        case .listResend: Self.decide(service, "decision-resend")
        case .typedInTheInbox: Self.send(service, "ship it tomorrow", ["ref": ref, "via": "inbox"])
        }

      let refused = first.held && second == .ownOption
      #expect(response.ok == !refused, "\(response.error ?? "sent")")
      #expect(try Self.sent(service).count == before + (refused ? 0 : 1))
      if refused {
        #expect(response.error?.contains("already holds your answer") == true)
        #expect(service.queue.sync { service.entries["s1"]?.pending.map(\.text) } == ["ship it"])
      }
    }
  }
}
