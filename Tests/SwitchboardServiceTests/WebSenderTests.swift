import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let phone = Caller.web(device: "phone-1")
/// The caller of the request that a `choose` from the phone page makes.
private let chosen = Caller.web(device: "phone-1", chosen: true)

extension Service {
  /// Appends the event to the session's stored events and applies it to the session's facts.
  fileprivate func apply(_ id: String, _ kind: String, _ data: JSON = [:]) throws -> Event {
    let event = try store.append(Event(session: id, t: nowMs(), kind: kind, data: data))
    queue.sync { entries[id]?.facts.apply(event) }
    return event
  }

  /// The arguments of a `choose` of the shown item's option at `index`, with the ref, label, action, and message that
  /// the phone page sends.
  fileprivate func choice(_ id: String, _ index: Int) throws -> [String: JSON] {
    let item = try shownItem(id)
    let option = try #require(item.options.indices.contains(index) ? item.options[index] : nil)
    var args: [String: JSON] = [
      "session": .string(id), "ref": .string(item.ref), "option": .string(String(index + 1)),
      "label": .string(option.label), "action": .string(option.action.rawValue),
    ]
    args["message"] = option.sentText.map(JSON.string)
    return args
  }

  /// Adds the live session s1 with `card` as its summary card.
  fileprivate func addLiveWithCard() throws {
    try addLive("s1", name: "s1")
    let response = handleOnLargeStack(Request(op: "summary-set", args: ["session": "s1", "card": card]))
    try #require(response.ok, "\(response.error ?? "")")
  }

  fileprivate func choose(_ args: [String: JSON], caller: Caller = phone) -> Response {
    handleOnLargeStack(Request(op: "choose", args: .object(args)), caller: caller)
  }
}

/// A held AskUserQuestion card with two options.
private let question: JSON = [
  "hook_event_name": "PermissionRequest", "tool_name": "AskUserQuestion",
  "tool_input": [
    "questions": [["question": "Which cap?", "options": [["label": "Read only"], ["label": "Read and write"]]]]
  ],
]

/// A held permission prompt for a Bash call.
private let permission: JSON = [
  "hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": "touch x"],
]

/// A session card with one option of each action that `sb summary set` takes.
private let card: JSON = [
  "summary": "It asks which way to go.",
  "options": [
    ["label": "Ship it", "action": "send", "message": "ship it"],
    ["label": "Tell it", "action": "reply"],
    ["label": "Done", "action": "done"],
    ["label": "Pause until Ana replies", "action": "pause"],
  ],
]

/// The data of the session's stored events of `kind`.
private func stored(_ service: Service, _ id: String, _ kind: String) throws -> [JSON] {
  try service.store.events(session: id, kinds: [kind]).map(\.data)
}

/// The `via` of each send row in the activity log.
private func sendVias(_ service: Service) throws -> [String?] {
  try service.store.activity().filter { $0.kind == "send" }.map { $0.data["via"]?.string }
}

private func refusesFromThePhone(_ response: Response) -> Bool {
  !response.ok && response.error?.contains("phone page") == true
}

/// Stage 1 of the phone answers plan: the phone page is a sender that acts for the user, but only through a
/// `choose` of a send, reply, or answer option, and the `send` and `answer` that the `choose` makes.
@Suite struct WebSenderTests {
  // MARK: sender

  @Test func thePhonePageSendsAChoose() throws {
    try withService { service, _ in
      let sender = try service.sender(of: "choose", origin: .mac, caller: phone)

      #expect(sender == .web("phone-1"))
    }
  }

  @Test(arguments: ["send", "answer"])
  func theRequestThatAPhoneChoiceMakesRunsAsThePhonePage(_ op: String) throws {
    try withService { service, _ in
      let sender = try service.sender(of: op, origin: .mac, caller: chosen)

      #expect(sender == .web("phone-1"))
    }
  }

  /// An op that the phone page may not send is refused, never placed as sbd or another sender. A `send` or an
  /// `answer` of its own would skip the checks of `chooseRequest`.
  @Test(arguments: [
    "send", "answer", "rm", "merge", "group-add", "summary-set", "reply", "ls", "hook", "wait", "done", "review",
    "cleanup", "new",
  ])
  func thePhonePageCantSendAnyOtherOp(_ op: String) throws {
    try withService { service, _ in
      #expect(throws: APIError.self) { try service.sender(of: op, origin: .mac, caller: phone) }
    }
  }

  @Test(arguments: ["choose", "rm", "merge", "group-add", "reply", "wait", "done"])
  func theRequestThatAPhoneChoiceMakesCantBeAnotherOp(_ op: String) throws {
    try withService { service, _ in
      #expect(throws: APIError.self) { try service.sender(of: op, origin: .mac, caller: chosen) }
    }
  }

  /// A `send` of its own could name any session, run a skill here, close the operator's reports, or attach images.
  @Test(
    arguments: [
      ["session": "s1", "text": "hi"], ["session": "s1", "text": "hi", "runHere": true],
      ["session": "s1", "text": "hi", "reports": [1]], ["session": "operator", "text": "hi"],
    ] as [JSON])
  func aSendOfThePhonePagesOwnIsRefused(_ args: JSON) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")

      let response = service.handleOnLargeStack(Request(op: "send", args: args), caller: phone)

      #expect(refusesFromThePhone(response), "\(response.error ?? "sent")")
      #expect(try stored(service, "s1", "sent").isEmpty)
    }
  }

  @Test func anAnswerOfThePhonePagesOwnIsRefused() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let asked = try service.apply("s1", "PermissionRequest", question)
      _ = try service.apply("s1", "deferred", ["card": .number(Double(asked.id))])

      let response = service.handleOnLargeStack(
        Request(op: "answer", args: ["session": "s1", "card": .number(Double(asked.id)), "behavior": "deny"]),
        caller: phone)

      #expect(refusesFromThePhone(response), "\(response.error ?? "answered")")
      #expect(try stored(service, "s1", "answered").isEmpty)
    }
  }

  @Test func aPhoneCallerFromAHostIsRefused() throws {
    try withService { service, _ in
      #expect(throws: APIError.self) {
        try service.sender(of: "choose", origin: .remote(.host("mini")), caller: phone)
      }
    }
  }

  /// `handle` runs a host's `hook` and `cli` without `route`, so the phone page must be refused before them too.
  @Test(arguments: ["hook", "cli", "choose", "send", "answer", "rm"], [false, true])
  func aPhoneRequestFromAHostIsRefusedBeforeItsOpRuns(_ op: String, _ isChosen: Bool) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")

      let response = service.handleOnLargeStack(
        Request(op: op, args: ["session": "s1"]), origin: .remote(.host("mini")), caller: isChosen ? chosen : phone)

      #expect(refusesFromThePhone(response), "\(response.error ?? "ran")")
    }
  }

  // MARK: attributed

  @Test func aPhoneRequestStaysTheUsersAndNamesTheDevice() throws {
    try withService { service, _ in
      let args = try service.attributedArgs(
        "send", ["session": "s1", "text": "hi", "via": "option", "device": "other"], caller: chosen)

      #expect(Service.isUser(args))
      #expect(args["via"] == "web")
      #expect(args["device"] == "phone-1")
    }
  }

  /// The passkey check found the user, so no field of the request makes a phone request Claude's.
  @Test(
    arguments: [[:], ["insideClaude": true], ["by": "claude"], ["caller": "s1"], ["from": "s1"]] as [JSON],
    ["choose", "send", "answer"])
  func noFieldMakesAPhoneRequestClaudes(_ fields: JSON, _ op: String) throws {
    try withService { service, _ in
      var request = fields.object ?? [:]
      request["session"] = "s1"

      let args = try service.attributedArgs(op, .object(request), caller: op == "choose" ? phone : chosen)

      #expect(Service.isUser(args))
      #expect(Service.author(args) == .you)
    }
  }

  /// No request field makes a socket client the phone page.
  @Test func aSocketClientThatClaimsThePhonePageIsUnverified() throws {
    try withService { service, _ in
      let terminal = Caller.client(pid: Int(getpid()), auditToken: nil)
      let claim: JSON = ["session": "s1", "via": "web", "device": "phone-1"]

      #expect(try service.sender(of: "choose", origin: .mac, caller: terminal) == .unverified)
      let args = try service.attributedArgs("choose", claim, caller: terminal)
      #expect(!Service.isUser(args))
      #expect(args["insideClaude"] == true)
    }
  }

  // MARK: choose of a session's card

  @Test func thePhonePageCanSendAnOption() throws {
    try withService { service, _ in
      try service.addLiveWithCard()
      service.queue.sync { service.activityOn = true }

      let response = service.choose(try service.choice("s1", 0))

      #expect(response.ok, "\(response.error ?? "sent")")
      let sent = try stored(service, "s1", "sent")
      #expect(sent.map { $0["text"] } == ["ship it"])
      #expect(sent.map { $0["by"] } == ["you"])
      #expect(try sendVias(service) == ["web"])
    }
  }

  /// The send starts the stopped session's claude. The home's removal stops no tmux server, so a real tmux here would
  /// outlive the test.
  @Test func aSendThatStartsClaudeStartsNoTmuxServer() throws {
    try withService { service, home in
      try service.addLiveWithCard()

      let response = service.choose(try service.choice("s1", 0))

      #expect(response.ok, "\(response.error ?? "sent")")
      #expect(try !stored(service, "s1", "started").isEmpty)
      #expect(!FileManager.default.fileExists(atPath: home.tmuxSocket))
    }
  }

  @Test func thePhonePageCanReply() throws {
    try withService { service, _ in
      try service.addLiveWithCard()
      service.queue.sync { service.activityOn = true }
      var args = try service.choice("s1", 1)
      args["text"] = "go left"

      let response = service.choose(args)

      #expect(response.ok, "\(response.error ?? "sent")")
      let sent = try stored(service, "s1", "sent")
      #expect(sent.map { $0["text"] } == ["go left"])
      #expect(sent.map { $0["by"] } == ["you"])
      #expect(try sendVias(service) == ["web"])
    }
  }

  /// The send that a phone choice makes is the user's even when the choice carries `insideClaude`.
  @Test(arguments: [0, 1])
  func aPhoneChoiceThatClaimsClaudeSendsAsTheUser(_ index: Int) throws {
    try withService { service, _ in
      try service.addLiveWithCard()
      service.queue.sync { service.activityOn = true }
      var args = try service.choice("s1", index)
      args["text"] = "go left"
      args["insideClaude"] = true

      let response = service.choose(args)

      #expect(response.ok, "\(response.error ?? "sent")")
      #expect(try stored(service, "s1", "sent").map { $0["by"] } == ["you"])
      #expect(try sendVias(service) == ["web"])
    }
  }

  @Test func thePhonePageCantPickAnotherAction() throws {
    try withService { service, _ in
      try service.addLiveWithCard()
      let args = try service.choice("s1", 2)
      try #require(args["action"] == "done")

      #expect(refusesFromThePhone(service.choose(args)))
      #expect(service.queue.sync { service.entries["s1"]?.session.done } != true)
    }
  }

  /// Without each of the ref, label, action, and message, the stale-item checks that read it would not run.
  @Test(arguments: ["ref", "label", "action", "message", "option"])
  func aPhoneChoiceThatLacksAFieldIsRefused(_ field: String) throws {
    try withService { service, _ in
      try service.addLiveWithCard()
      var args = try service.choice("s1", 0)
      args[field] = nil

      #expect(refusesFromThePhone(service.choose(args)))
    }
  }

  @Test func thePhonePageCantPickAPause() throws {
    try withService { service, _ in
      try service.addLiveWithCard()
      var args = try service.choice("s1", 3)
      try #require(args["action"] == "pause")
      args["text"] = "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"

      #expect(refusesFromThePhone(service.choose(args)))
    }
  }

  /// A pick of several options skips the label and action checks.
  @Test func aPhoneChoiceOfSeveralOptionsIsRefused() throws {
    try withService { service, _ in
      try service.addLiveWithCard()
      var args = try service.choice("s1", 0)
      args["options"] = ["1"]

      #expect(refusesFromThePhone(service.choose(args)))
    }
  }

  /// A reply to the operator's report sends to the Operator, which v1 of the phone page leaves to the Mac.
  @Test func thePhonePageCantReplyToTheOperatorsReport() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let event = try service.store.append(
        Event(session: "s1", t: 1, kind: OperatorReport.event, data: ["text": "Merge it?", "needsYou": true]))
      let report = try #require(OperatorReport(event))
      service.queue.sync { service.entries["s1"]!.facts.operatorItems.asks = [report] }
      try #require(try service.shownItem("s1").source == .report)
      var args = try service.choice("s1", 0)
      args["text"] = "yes"

      #expect(refusesFromThePhone(service.choose(args)))
    }
  }

  // MARK: cards

  @Test func thePhonePageCanAnswerAQuestion() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      // A deferred card answers with a message to the session, which needs no hook that waits.
      let asked = try service.apply("s1", "PermissionRequest", question)
      _ = try service.apply("s1", "deferred", ["card": .number(Double(asked.id))])
      let args = try service.choice("s1", 1)
      try #require(args["action"] == "answer")

      let response = service.choose(args)

      #expect(response.ok, "\(response.error ?? "answered")")
      #expect(try stored(service, "s1", "answered").map { $0["answers"] } == [["Read and write"]])
    }
  }

  @Test func aPhoneAnswerThatClaimsClaudeAnswersAsTheUser() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let asked = try service.apply("s1", "PermissionRequest", question)
      _ = try service.apply("s1", "deferred", ["card": .number(Double(asked.id))])
      var args = try service.choice("s1", 1)
      args["insideClaude"] = true

      let response = service.choose(args)

      #expect(response.ok, "\(response.error ?? "answered")")
      #expect(try stored(service, "s1", "answered").map { $0["answers"] } == [["Read and write"]])
    }
  }

  @Test func thePhonePageCantAllowAPermissionPrompt() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      _ = try service.apply("s1", "PermissionRequest", permission)
      let args = try service.choice("s1", 0)
      try #require(args["action"] == "allow")

      #expect(refusesFromThePhone(service.choose(args)))
    }
  }

  /// The `answer` op checks the card's kind itself, so the request that a phone choice makes can't answer another
  /// card even if the choice let it through.
  @Test(arguments: [["behavior": "allow"], ["behavior": "deny"], ["answers": ["yes"]]] as [JSON])
  func thePhonePageCantAnswerACardThatIsNotAQuestion(_ answer: JSON) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let asked = try service.apply("s1", "PermissionRequest", permission)
      var args = answer.object ?? [:]
      args["session"] = "s1"
      args["card"] = .number(Double(asked.id))

      let response = service.handleOnLargeStack(Request(op: "answer", args: .object(args)), caller: chosen)

      #expect(refusesFromThePhone(response), "\(response.error ?? "answered")")
    }
  }

  // MARK: Senders that don't change

  @Test func sbdsOwnChoiceOfAnotherActionStillRuns() throws {
    try withService { service, _ in
      try service.addLiveWithCard()
      var args = try service.choice("s1", 2)
      args["ref"] = nil

      let response = service.choose(args, caller: .inProcess)

      #expect(response.ok, "\(response.error ?? "done")")
    }
  }
}
