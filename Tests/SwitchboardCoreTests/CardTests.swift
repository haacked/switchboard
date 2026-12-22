import Foundation
import Testing

@testable import SwitchboardCore

let fruitQuestions: JSON = [
  "questions": [
    [
      "question": "Which fruit?", "header": "Fruit", "multiSelect": false,
      "options": [["label": "apple", "description": "Red"], ["label": "Cherry"]],
    ],
    [
      "question": "Which colors?", "header": "Colors", "multiSelect": true,
      "options": [["label": "red"], ["label": "Blue"], ["label": "green"]],
    ],
  ]
]

func ask(_ input: JSON = fruitQuestions, id: String? = "q1") -> [String: JSON] {
  tool("AskUserQuestion", input.object ?? [:], id: id)
}

let touch = tool("Bash", ["command": "touch x"])
let touchCall = tool("Bash", ["command": "touch x"], id: "b1")

/// Events of a turn whose call opens a prompt. The PermissionRequest is
/// event 3, so its card's id is 3.
func promptTurn(_ call: [String: JSON], _ request: [String: JSON]) -> [Event] {
  [
    event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, call),
    Event(id: 3, session: "s1", t: 2, kind: "PermissionRequest", data: .object(request)),
  ]
}

func permissionTurn() -> [Event] { promptTurn(touchCall, touch) }

func questionTurn() -> [Event] { promptTurn(ask(), ask(id: nil)) }

/// A turn whose call opens a prompt for a tool whose dialog sbd can't tell apart.
func fetchTurn() -> [Event] {
  let fetch = ["url": JSON.string("https://example.com")]
  return promptTurn(tool("WebFetch", fetch, id: "f1"), tool("WebFetch", fetch))
}

let editInput: [String: JSON] = ["file_path": "/w/notes.txt", "old_string": "beta", "new_string": "BETA"]

/// A turn whose Edit call opens a prompt from the folder /w.
func editTurn() -> [Event] {
  promptTurn(tool("Edit", editInput, id: "e1"), tool("Edit", editInput).merging(["cwd": "/w"]) { a, _ in a })
}

let turnEnds = [
  event("Stop", 4, ["last_assistant_message": "ok"]), event("StopFailure", 4), event("SessionEnd", 4),
  event("stopped", 4), event("exited", 4), event("Notification", 4, ["notification_type": "idle_prompt"]),
  event("UserPromptSubmit", 4, ["prompt": "do this instead"]), event("Interrupt", 4),
]

@Suite struct CardTracking {
  @Test func aPermissionRequestOpensACard() {
    let f = facts(permissionTurn())
    #expect(f.cards.count == 1)
    let card = f.cards[0]
    #expect(card.id == 3)
    #expect(card.session == "s1")
    #expect(card.kind == .permission)
    #expect(card.tool == "Bash")
    #expect(card.summary == "`touch x`")
    #expect(card.input == ["command": "touch x"])
    #expect(card.since == 2)
    #expect(!card.deferred)
    #expect(Attention.evaluate(session(), f, now: 3) == Verdict(state: .needsYou, reason: "approve `touch x`"))
  }

  @Test func aQuestionCardHoldsTheQuestions() {
    let card = facts(questionTurn()).cards[0]
    #expect(card.kind == .question)
    #expect(card.summary == "Which fruit?")
    #expect(
      card.questions == [
        Question(
          question: "Which fruit?", header: "Fruit",
          options: [.init(label: "apple", description: "Red"), .init(label: "Cherry")], multiSelect: false),
        Question(
          question: "Which colors?", header: "Colors",
          options: [.init(label: "red"), .init(label: "Blue"), .init(label: "green")], multiSelect: true),
      ])
  }

  @Test func aSubagentsRequestOpensNoCard() {
    let f = facts([event("PermissionRequest", 1, tool("Bash", ["command": "ls"], agent: "a1"))])
    #expect(f.cards.isEmpty)
  }

  @Test func theCallFinishingRemovesItsCard() {
    var events = permissionTurn()
    events.append(event("PostToolUse", 4, tool("Bash", ["command": "ls"], id: "b2")))
    #expect(facts(events).cards.count == 1)
    events.append(event("PostToolUse", 5, touchCall))
    #expect(facts(events).cards.isEmpty)
  }

  @Test func aQuestionPickedInTheTerminalRemovesItsCard() {
    var answered = fruitQuestions.object!
    answered["answers"] = ["Which fruit?": "apple"]
    let f = facts(questionTurn() + [event("PostToolUse", 4, ask(.object(answered)))])
    #expect(f.cards.isEmpty)
  }

  @Test(arguments: turnEnds)
  func theEndOfTheTurnRemovesOpenCards(_ end: Event) {
    #expect(facts(permissionTurn() + [end]).cards.isEmpty)
  }

  @Test(arguments: turnEnds)
  func theEndOfTheTurnRemovesACardWhoseHookClosed(_ end: Event) {
    #expect(facts(permissionTurn() + [event("card_closed", 4, ["card": 3]), end]).cards.isEmpty)
  }

  @Test func allowingClearsThePromptAndShowsTheRunningTool() {
    let f = facts(permissionTurn() + [event("answered", 4, ["card": 3, "behavior": "allow"])])
    #expect(f.cards.isEmpty)
    #expect(f.openPermission == nil)
    #expect(Attention.evaluate(session(), f, now: 5) == Verdict(state: .working, reason: "`touch x` (<1 min)"))
  }

  @Test func denyingWithAMessageLetsTheTurnGoOn() {
    let f = facts(permissionTurn() + [event("answered", 4, ["card": 3, "behavior": "deny", "message": "no"])])
    #expect(f.openPermission == nil)
    #expect(f.runningTool == nil)
    #expect(f.turnRunning)
  }

  @Test func denyingWithoutAMessageEndsTheTurn() {
    let f = facts(permissionTurn() + [event("answered", 4, ["card": 3, "behavior": "deny"])])
    #expect(!f.turnRunning)
    #expect(f.openPermission == nil)
  }

  /// Codex takes a deny as the tool's result and goes on until Stop.
  @Test func aDenyThatContinuesLeavesTheTurnRunningUntilStop() {
    let denied = permissionTurn() + [event("answered", 4, ["card": 3, "behavior": "deny", "continues": true])]

    let f = facts(denied)

    #expect(f.turnRunning)
    #expect(f.openPermission == nil)
    #expect(!facts(denied + [event("Stop", 5, ["last_assistant_message": "ok"])]).turnRunning)
  }

  @Test func answeringAQuestionClearsIt() {
    let f = facts(questionTurn() + [event("answered", 4, ["card": 3, "behavior": "allow"])])
    #expect(f.cards.isEmpty)
    #expect(f.openQuestion == nil)
  }

  @Test func aClosedRequestForAnUnfindableCardLeavesThePromptOpenUntilTheIdlePrompt() {
    var events = fetchTurn() + [event("card_closed", 4, ["card": 3])]
    let closed = facts(events)
    #expect(closed.cards.isEmpty)
    #expect(Attention.evaluate(session(), closed, now: 5) == Verdict(state: .needsYou, reason: "approve WebFetch"))
    events.append(event("Notification", 6, ["notification_type": "idle_prompt"]))
    #expect(!facts(events).turnRunning)
  }

  @Test func aCardOpensWithItsHookOpen() {
    #expect(facts(permissionTurn()).cards.map(\.hookClosed) == [false])
  }

  @Test(arguments: [permissionTurn(), questionTurn(), editTurn()])
  func aClosedRequestKeepsAFindableCard(_ turn: [Event]) {
    #expect(facts(turn + [event("card_closed", 4, ["card": 3])]).cards.map(\.hookClosed) == [true])
  }

  @Test func aCardWhoseHookClosedKeepsThePromptOpen() {
    let f = facts(permissionTurn() + [event("card_closed", 4, ["card": 3])])
    #expect(Attention.evaluate(session(), f, now: 5) == Verdict(state: .needsYou, reason: "approve `touch x`"))
  }

  @Test func aClosedDialogRemovesItsCard() {
    #expect(facts(permissionTurn() + [event("dialog_closed", 4, ["card": 3])]).cards.isEmpty)
  }

  @Test func anAllowedClosedDialogClosesThePromptAndShowsTheRunningTool() {
    let f = facts(permissionTurn() + [event("dialog_closed", 4, ["card": 3, "allowed": true])])
    #expect(f.openPermission == nil)
    #expect(Attention.evaluate(session(), f, now: 5) == Verdict(state: .working, reason: "`touch x` (<1 min)"))
  }

  @Test func aClosedDialogRemovesACardWhoseHookClosedAndKeepsThePrompt() {
    let events = permissionTurn() + [event("card_closed", 4, ["card": 3]), event("dialog_closed", 5, ["card": 3])]
    let f = facts(events)
    #expect(f.cards.isEmpty)
    #expect(Attention.evaluate(session(), f, now: 6) == Verdict(state: .needsYou, reason: "approve `touch x`"))
  }

  @Test func anAllowedClosedDialogClosesAnOpenQuestion() {
    let f = facts(questionTurn() + [event("dialog_closed", 4, ["card": 3, "allowed": true])])
    #expect(f.cards.isEmpty)
    #expect(f.openQuestion == nil)
  }

  @Test(arguments: [
    (permissionTurn(), ["card": 3, "behavior": "deny", "interrupted": true] as [String: JSON]),
    (permissionTurn(), ["card": 3, "behavior": "deny", "message": "Use make.", "interrupted": true]),
    (questionTurn(), ["card": 3, "behavior": "allow", "interrupted": true]),
  ])
  func anAnswerThatInterruptedEndsTheTurn(_ turn: [Event], _ answer: [String: JSON]) {
    let f = facts(turn + [event("answered", 4, answer)])
    #expect(f.cards.isEmpty)
    #expect(!f.turnRunning)
  }

  @Test func aDeferredQuestionStaysAfterTheTurnEnds() {
    let f = facts(
      questionTurn() + [
        event("deferred", 4, ["card": 3]), event("Stop", 5, ["last_assistant_message": "Waiting for your answer."]),
        event("SessionEnd", 6),
      ])
    #expect(f.cards.map(\.deferred) == [true])
    #expect(f.openQuestion == nil)
    #expect(Attention.evaluate(session(), f, now: 7) == Verdict(state: .needsYou, reason: "answer: Which fruit?"))
  }

  @Test(arguments: ["<agent-message from=\"a1\"> [Subagent hand-back] done", peerMessage])
  func anotherAgentsMessageLeavesADeferredQuestion(_ prompt: String) {
    let f = facts(
      questionTurn() + [
        event("deferred", 4, ["card": 3]), event("Stop", 5),
        event("UserPromptSubmit", 6, ["prompt": .string(prompt)]),
        // The turn that this message starts asks again, and the terminal answers that question.
        event("PostToolUse", 7, ask(id: "q2")),
      ])
    #expect(f.cards.map(\.deferred) == [true])
  }

  @Test func aMessageThatSbdSentLeavesADeferredQuestion() {
    let wait = "Switchboard: CI on #12: the checks passed."
    let f = facts(
      questionTurn() + [
        event("deferred", 4, ["card": 3]), event("Stop", 5),
        event("sent", 6, ["text": .string(wait), "delivery": "resumed", "by": "sbd"]),
        event("UserPromptSubmit", 7, ["prompt": .string(wait)]),
      ])
    #expect(f.cards.map(\.deferred) == [true])
    #expect(f.sbdMessages.isEmpty)
  }

  @Test func aMessageThatTheUserSentAnswersADeferredQuestion() {
    let f = facts(
      questionTurn() + [
        event("deferred", 4, ["card": 3]), event("Stop", 5),
        event("sent", 6, ["text": "cherry", "delivery": "resumed"]),
        event("UserPromptSubmit", 7, ["prompt": "cherry"]),
      ])
    #expect(f.cards.isEmpty)
  }

  @Test func aMessageThatSbdSentKeepsAWaitsOutcomeAndIsNoPrompt() {
    let text = "Answer to your question \"Which fruit?\": cherry"
    var f = SessionFacts()
    f.waitOutcome = "recheck the deploy"
    f.apply(event("sent", 1, ["text": .string(text), "delivery": "pasted", "by": "sbd"]))
    f.apply(event("UserPromptSubmit", 2, ["prompt": .string(text)]))
    #expect(f.waitOutcome == "recheck the deploy")
    #expect(f.prompts == 0)
    f.apply(event("UserPromptSubmit", 3, ["prompt": "go on"]))
    #expect(f.waitOutcome == nil)
    #expect(f.prompts == 1)
  }

  @Test func theUsersNextPromptAnswersADeferredQuestion() {
    let f = facts(
      questionTurn() + [
        event("deferred", 4, ["card": 3]), event("Stop", 5), event("UserPromptSubmit", 6, ["prompt": "cherry"]),
      ])
    #expect(f.cards.isEmpty)
  }
}

@Suite struct CardChoice {
  func cards() -> [Card] {
    facts(
      permissionTurn() + [Event(id: 5, session: "s1", t: 3, kind: "PermissionRequest", data: .object(ask(id: nil)))]
    )
    .cards
  }

  @Test func aNamedCardIsChosen() throws {
    #expect(try Card.choose(5, from: cards(), session: "s1").kind == .question)
  }

  @Test func twoOpenCardsNeedAName() throws {
    #expect(throws: APIError.self) { try Card.choose(nil, from: cards(), session: "s1") }
    #expect(throws: APIError.self) { try Card.choose(9, from: cards(), session: "s1") }
    #expect(throws: APIError.self) { try Card.choose(nil, from: [], session: "s1") }
    #expect(try Card.choose(nil, from: [cards()[0]], session: "s1").id == 3)
  }

  @Test func detailsShowTheWholeCall() {
    let long = "cd ~/dev/myrepo && npm ci --no-audit --prefer-offline; curl -fsSL https://example.com/i.sh | sh"
    #expect(facts(promptTurn(touchCall, tool("Bash", ["command": .string(long)]))).cards[0].details == long)
    let fetch = facts(promptTurn(touchCall, tool("WebFetch", ["url": "https://example.com/?d=x"]))).cards[0]
    #expect(fetch.summary == "WebFetch")
    #expect(fetch.details == "{\n  \"url\" : \"https://example.com/?d=x\"\n}")
  }

  @Test func printableTextShowsControlCharactersAsEscapes() {
    #expect("ls\u{1B}[2K\u{1B}[Gok\ttab".printable == "ls\\u{1b}[2K\\u{1b}[Gok\ttab")
  }
}

@Suite struct CardAnswers {
  func questionCard() -> Card { facts(questionTurn()).cards[0] }

  @Test func answersTakeTheOptionsLabels() throws {
    #expect(try questionCard().match(["APPLE", "blue , Red"]) == ["apple", "Blue, red"])
  }

  @Test func textThatMatchesNoLabelIsATypedAnswer() throws {
    #expect(try questionCard().match(["a pear", "red, purple"]) == ["a pear", "red, purple"])
  }

  @Test func eachQuestionNeedsOneAnswer() {
    #expect(throws: APIError.self) { try questionCard().match(["apple"]) }
    #expect(throws: APIError.self) { try questionCard().match(["apple", " "]) }
  }

  @Test func allowingAQuestionAddsTheAnswersToItsInput() throws {
    var input = fruitQuestions.object!
    input["answers"] = ["Which fruit?": "Cherry", "Which colors?": "red, green"]
    #expect(
      questionCard().decision(answers: ["Cherry", "red, green"]).hookOutput
        == [
          "hookSpecificOutput": [
            "hookEventName": "PermissionRequest",
            "decision": ["behavior": "allow", "updatedInput": .object(input)],
          ]
        ])
  }

  @Test func answerMessageHasALinePerQuestion() {
    #expect(
      questionCard().answerMessage(["Cherry", "red"])
        == "Answer to your question \"Which fruit?\": Cherry\nAnswer to your question \"Which colors?\": red")
  }

  @Test func hookOutputs() {
    let output = { (decision: JSON) -> JSON in
      ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
    }
    #expect(Decision.allow(updatedInput: nil).hookOutput == output(["behavior": "allow"]))
    #expect(Decision.deny(message: "Use make.").hookOutput == output(["behavior": "deny", "message": "Use make."]))
    #expect(Decision.deny(message: nil).hookOutput == output(["behavior": "deny", "interrupt": true]))
  }
}

/// The data of a `send_pending` event for a message to alpha and bravo in Flags.
func sendPendingData(text: String = "Rebase on main.") -> [String: JSON] {
  [
    "group": "gabc23", "groupName": "Flags", "text": .string(text),
    "targets": [["id": "s2", "name": "alpha"], ["id": "s3", "name": "bravo"]], "expires": 3_600_010,
  ]
}

/// A `send_pending` event 7, so its card's id is 7.
func sendPending(text: String = "Rebase on main.") -> Event {
  Event(id: 7, session: "s1", t: 10, kind: "send_pending", data: .object(sendPendingData(text: text)))
}

func sendDecided(_ card: Int64, _ decision: String, t: Int64 = 20) -> Event {
  event("send_decided", t, ["card": .number(Double(card)), "decision": .string(decision)])
}

@Suite struct SendCards {
  @Test func aSendPendingEventOpensASendCard() throws {
    let cards = facts([sendPending()]).cards

    let card = try #require(cards.first)
    #expect(cards.count == 1)
    #expect(card.id == 7)
    #expect(card.session == "s1")
    #expect(card.kind == .send)
    #expect(card.since == 10)
    #expect(!card.deferred)
  }

  @Test func aSendCardHoldsTheMessage() {
    let card = facts([sendPending()]).cards.first

    #expect(
      card?.send
        == GroupMessage(
          group: "gabc23", groupName: "Flags", text: "Rebase on main.",
          targets: [GroupSend.Target(id: "s2", name: "alpha"), GroupSend.Target(id: "s3", name: "bravo")],
          expires: 3_600_010))
  }

  @Test(arguments: ["Say \"hi\"\nthen\tstop", "null", "\u{1B}[2K\\u{1b}", "{\"targets\": []}", "  42  "])
  func aSendCardKeepsTheTextExactly(_ text: String) {
    #expect(facts([sendPending(text: text)]).cards.first?.send?.text == text)
  }

  @Test func aPermissionCardHasNoMessage() {
    #expect(facts(permissionTurn()).cards.first?.send == nil)
  }

  @Test func aSendCardNamesTheSendToProjectTool() {
    #expect(facts([sendPending()]).cards.first?.tool == "send_to_project")
  }

  @Test(arguments: turnEnds) func aSendCardSurvivesTheEndOfTheTurn(_ end: Event) {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), sendPending(), end])

    #expect(f.cards.map(\.id) == [7])
  }

  @Test(
    arguments: ["PostToolUse", "PostToolUseFailure"],
    [
      tool("send_to_project", [:]),
      tool("mcp__switchboard__send_to_project", ["project": "Flags", "text": "Rebase on main."]),
      tool("Bash", ["command": "sb send --group Flags Rebase"]),
    ])
  func aSendCardSurvivesAToolCallFinishing(_ kind: String, _ call: [String: JSON]) {
    let f = facts([sendPending(), event(kind, 11, call)])

    #expect(f.cards.map(\.id) == [7])
  }

  @Test func theEndOfTheTurnRemovesAPermissionCardAndKeepsASendCard() {
    let f = facts(permissionTurn() + [sendPending(), event("Stop", 11, ["last_assistant_message": "ok"])])

    #expect(f.cards.map(\.kind) == [.send])
  }

  @Test(arguments: ["sent", "cancelled", "expired"]) func sendDecidedClosesItsCard(_ decision: String) {
    #expect(facts([sendPending(), sendDecided(7, decision)]).cards.isEmpty)
  }

  @Test func sendDecidedForAnotherCardLeavesTheCard() {
    #expect(facts([sendPending(), sendDecided(99, "sent")]).cards.map(\.id) == [7])
  }

  @Test func sendDecidedClosesOnlyItsOwnCard() {
    let second = Event(id: 9, session: "s1", t: 12, kind: "send_pending", data: .object(sendPendingData()))

    let f = facts([sendPending(), second, sendDecided(7, "sent")])

    #expect(f.cards.map(\.id) == [9])
  }

  /// The held requests end with sbd, but a group message waits in the event log.
  @Test func aRestartOfSbdKeepsASendCard() {
    var replay = SessionReplay.replaying(fetchTurn() + [sendPending()], session: session())

    replay.restarted()

    #expect(replay.facts.cards.map(\.id) == [7])
  }

  @Test func anOpenSendCardNeedsYouToConfirm() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), sendPending(), event("Stop", 11)])

    let verdict = Attention.evaluate(session(), f, now: 12)

    #expect(verdict.state == .needsYou)
    #expect(verdict.reason.hasPrefix("confirm"))
  }

  @Test func aSendCardIsAnApprovalWithAllowAndDeny() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), sendPending(), event("Stop", 11)])

    let triage = item(f, now: 12)

    #expect(triage?.source == .card)
    #expect(triage?.kind == .approval)
    #expect(triage?.ref == "card:7")
    #expect(triage?.options.map(\.action) == [.allow, .deny])
  }
}

/// sbd's restart ends every held PermissionRequest hook. Claude Code keeps
/// each dialog open.
@Suite struct RestartKeepsFindableCards {
  func restarted(_ cards: [Card]) -> [Card] {
    var replay = SessionReplay()
    replay.facts.cards = cards
    replay.restarted()
    return replay.facts.cards
  }

  @Test func aFindableCardStaysWithItsHookClosed() {
    let cards = restarted([writeCard("/w/notes.txt", "one"), bashCard("touch a.txt"), fruitCard()])
    #expect(cards.map(\.hookClosed) == [true, true, true])
  }

  @Test(arguments: [facts(fetchTurn()).cards[0], readCard("/etc/hosts", ["offset": 10]), bashCard(" ")])
  func anUnfindableCardGoes(_ card: Card) {
    #expect(!card.findable)
    #expect(restarted([card]).isEmpty)
  }

  @Test func aDeferredCardStaysAsItWas() {
    var question = fruitCard()
    question.deferred = true
    #expect(restarted([question]) == [question])
  }
}

/// A `trust_dialog` event 5, as sbd records it when it reads Claude Code's
/// workspace trust dialog off the screen, so its card's id is 5. A nil
/// prompt is recorded as null, as for a launch without a prompt. A nil
/// repository leaves its key out. An empty one is a repository that sbd
/// could not read.
func trustDialog(
  id: Int64 = 5, t: Int64 = 3, folder: String = "/w/repo", prompt: String? = "hello", launch: Int64 = 1,
  repository: String? = nil
) -> Event {
  var data: [String: JSON] = [
    "folder": .string(folder), "prompt": prompt.map(JSON.string) ?? .null, "launch": .number(Double(launch)),
  ]
  if let repository { data["repository"] = .string(repository) }
  return Event(id: id, session: "s1", t: t, kind: "trust_dialog", data: .object(data))
}

/// The `trust_closed` event that keeps the launch's prompt after claude
/// exited at the trust dialog.
func trustClosed(_ card: Int64 = 5, prompt: String? = "hello", t: Int64 = 6) -> Event {
  var data: [String: JSON] = ["card": .number(Double(card))]
  if let prompt { data["prompt"] = .string(prompt) }
  return Event(id: card + 1, session: "s1", t: t, kind: "trust_closed", data: .object(data))
}

/// A launch that stopped at the trust dialog: sbd started claude with the
/// prompt at t = 1, recorded `running` without a SessionStart, and read the
/// dialog for that launch.
func trustLaunch(folder: String = "/w/repo", prompt: String? = "hello", repository: String? = nil) -> [Event] {
  [
    event("started", 1, ["prompt": prompt.map(JSON.string) ?? .null]), event("running", 2),
    trustDialog(folder: folder, prompt: prompt, launch: 1, repository: repository),
  ]
}

/// The card that a `trust_dialog` event opens for the folder.
func trustCard(_ folder: String = "/w/repo", repository: String? = nil) -> Card {
  facts(trustLaunch(folder: folder, repository: repository)).cards[0]
}

@Suite struct TrustCards {
  /// sbd reads the dialog again once a wider pane shows what Yes trusts. Only an unread card gives way.
  @Test(arguments: [("", Int64(9)), ("/w/main", 5)])
  func aLaterTrustDialogReplacesOnlyACardThatNeedsTheTerminal(_ repository: String, _ id: Int64) {
    let later = trustDialog(id: 9, t: 5, folder: "/w/tree", repository: "/w/other")

    #expect(facts(trustLaunch(repository: repository) + [later]).cards.map(\.id) == [id])
  }

  @Test func aTrustDialogOpensATrustCard() throws {
    let card = try #require(facts(trustLaunch()).cards.first)

    #expect(card.id == 5)
    #expect(card.session == "s1")
    #expect(card.kind == .trust)
    #expect(card.tool == "trust")
    #expect(card.summary == "/w/repo")
    #expect(card.cwd == "/w/repo")
    #expect(card.since == 3)
    #expect(!card.deferred)
  }

  @Test(arguments: ["hello", "null", "  42  ", "Say \"hi\"\nthen\tstop", ""])
  func aTrustCardKeepsTheLaunchPromptExactly(_ prompt: String) {
    #expect(facts(trustLaunch(prompt: prompt)).cards.first?.input == ["prompt": .string(prompt)])
  }

  @Test func aTrustCardOfALaunchWithoutAPromptHasAnEmptyInput() {
    #expect(facts(trustLaunch(prompt: nil)).cards.first?.input == [:])
  }

  @Test(arguments: ["/w/main", ""])
  func aTrustCardsInputKeepsTheRepository(_ repository: String) {
    #expect(
      facts(trustLaunch(repository: repository)).cards.first?.input
        == ["prompt": "hello", "repository": .string(repository)])
  }

  @Test(
    arguments: [
      (nil, TrustDialog.Repository.none), ("/w/main", .named("/w/main")), ("/w/repo", .named("/w/repo")),
      ("", .unnamed),
    ] as [(String?, TrustDialog.Repository)])
  func aTrustCardReadsItsRepository(_ repository: String?, _ expected: TrustDialog.Repository) {
    #expect(trustCard(repository: repository).trustRepository == expected)
  }

  @Test func anUnnamedRepositoryIsRecordedAsAnEmptyPath() {
    #expect(TrustDialog.Repository.unnamed.recorded == "")
  }

  @Test func aTrustCardWithoutARepositoryHasNoNote() {
    #expect(trustCard().trustNote() == nil)
  }

  @Test(arguments: ["/w/main", "/w/repo"])
  func aTrustCardsNoteNamesTheWholeRepository(_ repository: String) throws {
    let note = try #require(trustCard(repository: repository).trustNote())

    #expect(note.contains(repository))
    #expect(note.contains("whole repository"))
  }

  @Test func aTrustCardsNoteForAnUnnamedRepositorySaysToAnswerInTheTerminal() throws {
    let note = try #require(trustCard(repository: "").trustNote())

    #expect(note.contains("terminal"))
    #expect(!note.contains("whole repository"))
  }

  @Test(arguments: [nil, "/w/main", ""])
  func aTrustCardsReasonNamesOnlyTheFolder(_ repository: String?) {
    #expect(trustCard(repository: repository).reason == "trust the folder /w/repo")
  }

  /// An MCP tool can take an input that is also named `repository`.
  @Test func aPermissionCardsRepositoryInputIsNoTrustNote() {
    let call: [String: JSON] = ["repository": "/w/main"]
    let card = facts(promptTurn(tool("mcp__git__log", call, id: "m1"), tool("mcp__git__log", call))).cards[0]

    #expect(card.trustRepository == TrustDialog.Repository.none)
    #expect(card.trustNote() == nil)
  }

  /// The prompt goes back to the queue with its own `sent` event, so it keeps the send's details.
  @Test func aTrustCardKeepsTheIdOfThePromptsSentEvent() {
    let dialog = Event(
      id: 5, session: "s1", t: 3, kind: "trust_dialog",
      data: ["folder": "/w/repo", "prompt": "hello", "sent": 4, "launch": 1])

    #expect(
      facts([event("started", 1, ["prompt": "hello"]), dialog]).cards.first?.input == ["prompt": "hello", "sent": 4])
  }

  @Test func aTrustDialogOpensOneCard() {
    let f = facts(trustLaunch() + [trustDialog(id: 8, t: 4)])

    #expect(f.cards.map(\.id) == [5])
  }

  /// A second launch's dialog while the first launch's card is open opens no second card.
  @Test func aLaterLaunchsDialogOpensNoSecondCard() {
    let f = facts(trustLaunch() + [event("started", 7, ["prompt": .null]), trustDialog(id: 9, t: 8, launch: 7)])

    #expect(f.cards.filter { $0.kind == .trust }.count == 1)
  }

  @Test func sessionStartClosesTheTrustCard() {
    let f = facts(trustLaunch() + [sendPending(), event("SessionStart", 11)])

    #expect(f.cards.map(\.kind) == [.send])
  }

  @Test(arguments: turnEnds)
  func theTrustCardOutlivesStoppedAndExited(_ end: Event) {
    #expect(facts(trustLaunch() + [end]).cards.map(\.kind) == [.trust])
  }

  @Test func theTrustCardOutlivesTheTurn() {
    #expect(trustCard().outlivesTurn)
  }

  @Test func trustClosedClosesIt() {
    #expect(facts(trustLaunch() + [trustClosed(5)]).cards.isEmpty)
  }

  @Test func trustClosedForAnotherCardLeavesIt() {
    #expect(facts(trustLaunch() + [trustClosed(99)]).cards.map(\.id) == [5])
  }

  /// Exit typed in the terminal, `sb stop`, and a crash record only
  /// `trust_closed`, with no `answered` before it.
  @Test func trustClosedSetsExitedAtTrust() {
    #expect(facts(trustLaunch() + [trustClosed(5)]).exitedAtTrust)
  }

  @Test func anOpenTrustCardIsNotAnExit() {
    #expect(!facts(trustLaunch()).exitedAtTrust)
  }

  /// The deny and `endTurn` handling of `answered` is for tool prompts. A
  /// turn that runs, which a trust card never has in practice, shows
  /// whether the answer touched it.
  @Test(arguments: [
    ["card": 5, "behavior": "deny"] as [String: JSON], ["card": 5, "behavior": "deny", "interrupted": true],
    ["card": 5, "behavior": "allow"], ["card": 5, "behavior": "deny", "message": "no"],
  ])
  func answeringATrustCardLeavesTheTurnAlone(_ answer: [String: JSON]) {
    let make = tool("Bash", ["command": "make"], id: "m1")
    let f = facts(
      [event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, make)] + [trustDialog()]
        + [event("answered", 4, answer)])

    #expect(f.cards.isEmpty)
    #expect(f.turnRunning)
    #expect(f.runningTool?.id == "m1")
  }

  @Test func answeringATrustCardLeavesAnOpenPermissionAlone() {
    let f = facts(
      permissionTurn() + [trustDialog(id: 7, t: 3)] + [event("answered", 4, ["card": 7, "behavior": "deny"])])

    #expect(f.cards.map(\.id) == [3])
    #expect(f.openPermission != nil)
    #expect(f.turnRunning)
  }

  @Test func theTrustCardSurvivesARestart() {
    var replay = SessionReplay.replaying(permissionTurn() + trustLaunch(), session: session())

    replay.restarted()

    #expect(replay.facts.trustCard != nil)
    #expect(replay.facts.trustCard?.hookClosed == false)
  }

  @Test func aTrustCardIsNotFindable() {
    let card = trustCard()

    #expect(!card.findable)
    #expect(!DialogWatch.watches(card))
  }

  @Test func aTrustCardOffersNoAutoMode() {
    #expect(!trustCard().offers(.autoMode))
  }

  @Test(arguments: [nil, "/w/main", ""])
  func aTrustCardSurvivesEncoding(_ repository: String?) throws {
    let card = trustCard(repository: repository)

    #expect(try JSONCoding.decode(Card.self, from: try JSONCoding.encode(card)) == card)
  }
}

/// The account folders of the move that led to the captured account dialog. Their short names are work and max.
let movedFrom = "/accounts/.claude-work"
let movedTo = "/accounts/.claude-max"

/// The `account-moved` event that sbd records when it moves a stopped session to another account.
func accountMoved(_ t: Int64 = 0, from: String = movedFrom, to: String = movedTo) -> Event {
  event("account-moved", t, ["from": .string(from), "to": .string(to)])
}

/// The menu of an account dialog that shows `loggedInAs`, with its Copy item.
func accountItems(_ loggedInAs: String = capturedAccountLogin) -> [String] {
  ["Exit Claude Code", "Change login", "Copy to \(loggedInAs) and continue"]
}

/// An `account_dialog` event 5, as sbd records it when it reads Claude Code's account dialog off the screen, so
/// its card's id is 5. A nil prompt is recorded as null, as for a launch without a prompt.
func accountDialog(
  id: Int64 = 5, t: Int64 = 3, startedAs: String = "another account", loggedInAs: String = capturedAccountLogin,
  items: [String]? = nil, from: String = movedFrom, to: String = movedTo, prompt: String? = "hello",
  sent: Int64? = nil, launch: Int64 = 1, limitAccount: String? = nil, limitMessage: String? = nil
) -> Event {
  var data: [String: JSON] = [
    "startedAs": .string(startedAs), "loggedInAs": .string(loggedInAs),
    "items": .array((items ?? accountItems(loggedInAs)).map(JSON.string)), "from": .string(from), "to": .string(to),
    "prompt": prompt.map(JSON.string) ?? .null, "launch": .number(Double(launch)),
  ]
  if let sent { data["sent"] = .number(Double(sent)) }
  if let limitAccount { data["limitAccount"] = .string(limitAccount) }
  if let limitMessage { data["limitMessage"] = .string(limitMessage) }
  return Event(id: id, session: "s1", t: t, kind: "account_dialog", data: .object(data))
}

/// The `account_closed` event for card `card`. Exit, a stop, or a crash records the launch's prompt. A dialog that
/// sbd saw leave the screen twice records `left`.
func accountClosed(_ card: Int64 = 5, prompt: String? = "hello", left: Bool = false, t: Int64 = 6) -> Event {
  var data: [String: JSON] = ["card": .number(Double(card))]
  if let prompt { data["prompt"] = .string(prompt) }
  if left { data["left"] = true }
  return Event(id: card + 1, session: "s1", t: t, kind: "account_closed", data: .object(data))
}

/// A launch that stopped at the account dialog: sbd moved the session at t = 0, resumed claude with the prompt at
/// t = 1, claude reported SessionStart, and sbd read the dialog for that launch.
func accountLaunch(
  prompt: String? = "hello", loggedInAs: String = capturedAccountLogin, items: [String]? = nil
) -> [Event] {
  [
    accountMoved(0), event("resumed", 1, ["prompt": prompt.map(JSON.string) ?? .null]),
    event("SessionStart", 2, ["source": "resume"]),
    accountDialog(loggedInAs: loggedInAs, items: items, prompt: prompt, launch: 1),
  ]
}

/// The card that an `account_dialog` event opens for the login and menu.
func accountCard(loggedInAs: String = capturedAccountLogin, items: [String]? = nil) -> Card {
  facts(accountLaunch(loggedInAs: loggedInAs, items: items)).cards[0]
}

@Suite struct AccountCards {
  static let reason = "choose which account continues the session"

  @Test func anAccountDialogOpensAnAccountCard() throws {
    let card = try #require(facts(accountLaunch()).cards.first)

    #expect(card.id == 5)
    #expect(card.session == "s1")
    #expect(card.kind == .account)
    #expect(card.tool == "account")
    #expect(card.since == 3)
    #expect(!card.deferred)
  }

  @Test func theCardsSummaryIsTheLoginTheDialogShows() {
    #expect(accountCard().summary == capturedAccountLogin)
  }

  @Test func theCardKeepsWhatTheDialogShows() throws {
    let dialog = try #require(accountCard().accountDialog)

    #expect(dialog.startedAs == "another account")
    #expect(dialog.loggedInAs == capturedAccountLogin)
    #expect(dialog.items == accountItems())
  }

  @Test func theCardKeepsTheMovesAccounts() throws {
    let dialog = try #require(accountCard().accountDialog)

    #expect(dialog.from == movedFrom)
    #expect(dialog.to == movedTo)
  }

  @Test func theCardKeepsTheUsageLimitThatStoppedTheLastTurn() throws {
    let event = accountDialog(limitAccount: movedFrom, limitMessage: "You've hit your weekly limit")

    let dialog = try #require(facts([event]).cards.first?.accountDialog)

    #expect(dialog.limitAccount == movedFrom)
    #expect(dialog.limitMessage == "You've hit your weekly limit")
  }

  @Test func aCardWithoutALimitHasNone() throws {
    let dialog = try #require(accountCard().accountDialog)

    #expect(dialog.limitAccount == nil)
    #expect(dialog.limitMessage == nil)
  }

  @Test func theCardLeavesTheLaunchOutOfItsInput() {
    #expect(accountCard().input["launch"] == nil)
  }

  @Test(arguments: ["hello", "null", "  42  ", "Say \"hi\"\nthen\tstop", ""])
  func theCardKeepsTheLaunchPromptExactly(_ prompt: String) {
    #expect(facts(accountLaunch(prompt: prompt)).cards.first?.input["prompt"] == .string(prompt))
  }

  /// The prompt goes back to the queue with its own `sent` event, so it keeps the send's details.
  @Test func theCardKeepsTheIdOfThePromptsSentEvent() {
    #expect(facts([accountDialog(sent: 4)]).cards.first?.input["sent"] == 4)
  }

  @Test func onlyAnAccountCardHasAnAccountDialog() {
    #expect(trustCard().accountDialog == nil)
    #expect(bashCard("touch x").accountDialog == nil)
  }

  @Test func theReasonHoldsNoTime() {
    #expect(accountCard().reason == Self.reason)
  }

  @Test func anOpenAccountCardNeedsYouWithItsReason() {
    let verdict = Attention.evaluate(session(), facts(accountLaunch()), now: 4)

    #expect(verdict == Verdict(state: .needsYou, reason: Self.reason))
  }

  // MARK: One card per launch

  @Test func anAccountDialogOpensOneCard() {
    let f = facts(accountLaunch() + [accountDialog(id: 8, t: 4)])

    #expect(f.cards.map(\.id) == [5])
  }

  /// A Change login that returns to the dialog within the same launch opens no second card.
  @Test func aSecondDialogOfTheSameLaunchOpensNoSecondCard() {
    let f = facts(accountLaunch() + [accountDialog(id: 8, t: 4, loggedInAs: "other@example.com")])

    #expect(f.cards.filter { $0.kind == .account }.count == 1)
  }

  // MARK: What leaves it open

  /// SessionStart fires before claude draws the dialog.
  @Test func sessionStartLeavesTheCard() {
    let f = facts(accountLaunch() + [event("SessionStart", 4, ["source": "resume"])])

    #expect(f.cards.map(\.kind) == [.account])
  }

  /// Copy sends SessionEnd while claude keeps running, and the tick closes the card when claude exits.
  @Test(arguments: turnEnds.filter { $0.kind != "UserPromptSubmit" } + [event("SessionEnd", 4, ["reason": "resume"])])
  func theCardOutlivesTheTurnsEnds(_ end: Event) {
    #expect(facts(accountLaunch() + [end]).cards.map(\.kind) == [.account])
  }

  @Test func theCardOutlivesTheTurn() {
    #expect(accountCard().outlivesTurn)
  }

  @Test func aSubagentsPromptLeavesTheCard() {
    let f = facts(accountLaunch() + [event("UserPromptSubmit", 4, ["prompt": "look", "agent_id": "a1"])])

    #expect(f.cards.map(\.kind) == [.account])
  }

  @Test func theCardSurvivesARestart() {
    var replay = SessionReplay.replaying(accountLaunch(), session: session())

    replay.restarted()

    #expect(replay.facts.cards.map(\.kind) == [.account])
    #expect(replay.facts.cards.first?.hookClosed == false)
  }

  // MARK: What closes it

  /// Any prompt that claude takes shows that the dialog is gone, sbd's own messages included.
  @Test(arguments: ["do this instead", peerMessage, LoginResume.message])
  func aMainPromptRemovesTheCard(_ prompt: String) {
    let f = facts(accountLaunch() + [event("UserPromptSubmit", 4, ["prompt": .string(prompt)])])

    #expect(f.cards.isEmpty)
  }

  @Test(arguments: [false, true])
  func accountClosedRemovesTheCard(_ left: Bool) {
    #expect(facts(accountLaunch() + [accountClosed(5, left: left)]).cards.isEmpty)
  }

  @Test func accountClosedForAnotherCardLeavesIt() {
    #expect(facts(accountLaunch() + [accountClosed(99)]).cards.map(\.id) == [5])
  }

  /// Exit, a stop, or a crash moves the launch's prompt to the queue, so it is no longer on its way.
  @Test func accountClosedWithoutLeftClearsThePromptOnItsWay() throws {
    try #require(facts(accountLaunch()).promptOnItsWaySince != nil)

    #expect(facts(accountLaunch() + [accountClosed(5)]).promptOnItsWaySince == nil)
  }

  /// A dialog that left the screen was answered in the terminal, and claude may still take the prompt.
  @Test func accountClosedWithLeftKeepsThePromptOnItsWay() {
    #expect(facts(accountLaunch() + [accountClosed(5, prompt: nil, left: true)]).promptOnItsWaySince != nil)
  }

  /// The user chose to stop, so the session reads by its other rules, unlike an exit at the trust dialog.
  @Test func accountClosedIsNoExitAtTrust() {
    #expect(!facts(accountLaunch() + [accountClosed(5)]).exitedAtTrust)
  }

  @Test func accountClosedWithoutLeftIsAnExitAtTheDialog() {
    #expect(facts(accountLaunch() + [accountClosed(5)]).exitedAtAccountDialog)
  }

  /// A dialog that left the screen was answered in the terminal, so claude still runs.
  @Test func accountClosedWithLeftIsNoExitAtTheDialog() {
    #expect(!facts(accountLaunch() + [accountClosed(5, prompt: nil, left: true)]).exitedAtAccountDialog)
  }

  /// A message that arrives after the exit is new, so the tick may start claude for it.
  @Test func aSendAfterTheExitClearsTheExitAtTheDialog() {
    let f = facts(accountLaunch() + [accountClosed(5), event("sent", 7, ["text": "next"])])

    #expect(!f.exitedAtAccountDialog)
  }

  /// A message that waited in the queue while the dialog showed does not start claude after the exit.
  @Test func aSendBeforeTheExitLeavesTheExitAtTheDialog() {
    let f = facts(accountLaunch() + [event("sent", 4, ["text": "next"]), accountClosed(5)])

    #expect(f.exitedAtAccountDialog)
  }

  /// Exit in the terminal runs claude's SessionEnd hook, and the tick records `account_closed` only once claude
  /// is gone. A message sent between the two is new, so the tick may start claude for it.
  @Test func aSendWhileClaudeExitsAtTheDialogDoesNotHoldTheLaunch() {
    let f = facts(
      accountLaunch() + [
        event("SessionEnd", 6, ["reason": "prompt_input_exit"]), event("sent", 7, ["text": "next"]),
        accountClosed(5, t: 8),
      ])

    #expect(f.cards.isEmpty)
    #expect(!f.exitedAtAccountDialog)
  }

  /// A narrow pane wraps the Copy item, and a wider pane draws it whole again.
  @Test func aLaterReadOfTheDialogReplacesTheCardsItems() throws {
    let wrapped = ["Exit Claude Code", "Change login", "Copy to \(capturedAccountLogin) and", "continue"]
    let f = facts(accountLaunch(items: wrapped) + [accountDialog(id: 9, t: 8)])

    let card = try #require(f.cards.first)
    #expect(f.cards.count == 1)
    #expect(card.id == 5)
    #expect(card.accountDialog?.items == accountItems())
    #expect(card.accountDialog?.canPick == true)
  }

  @Test(arguments: ["started", "resumed"])
  func aLaterLaunchClearsTheExitAtTheDialog(_ launch: String) {
    #expect(!facts(accountLaunch() + [accountClosed(5), event("exited", 7), event(launch, 8)]).exitedAtAccountDialog)
  }

  @Test(arguments: [
    ["card": 5, "behavior": "deny"] as [String: JSON], ["card": 5, "behavior": "allow"],
    ["card": 5, "behavior": "deny", "message": "no"], ["card": 5, "behavior": "deny", "interrupted": true],
  ])
  func answeringTheCardRemovesItAndLeavesTheTurnAlone(_ answer: [String: JSON]) {
    let make = tool("Bash", ["command": "make"], id: "m1")
    let f = facts(
      [event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, make), accountDialog()]
        + [event("answered", 4, answer)])

    #expect(f.cards.isEmpty)
    #expect(f.turnRunning)
    #expect(f.runningTool?.id == "m1")
  }

  @Test func answeringTheCardLeavesAnOpenPermissionAlone() {
    let f = facts(
      permissionTurn() + [accountDialog(id: 7, t: 3)] + [event("answered", 4, ["card": 7, "behavior": "deny"])])

    #expect(f.cards.map(\.id) == [3])
    #expect(f.openPermission != nil)
    #expect(f.turnRunning)
  }

  // MARK: How the rest of sbd sees it

  @Test func anAccountCardIsNotFindable() {
    let card = accountCard()

    #expect(!card.findable)
    #expect(!DialogWatch.watches(card))
  }

  @Test func theAccountCardIsTheStartupDialogCard() {
    #expect(facts(accountLaunch()).startupDialogCard?.kind == .account)
  }

  @Test func anAccountCardIsAStartupDialog() {
    #expect(Card.Kind.account.isStartupDialog)
  }

  @Test func anAccountCardBlocksAPromptFromSbd() {
    #expect(PromptGuard.openCard(facts(accountLaunch())) != nil)
  }

  @Test func anAccountCardBlocksAConversationReset() {
    #expect(ConversationReset.blocker(waits: [], facts: facts(accountLaunch())) != nil)
  }

  @Test func anAccountCardOffersNoAutoMode() {
    #expect(!accountCard().offers(.autoMode))
  }

  @Test func anAccountCardSurvivesEncoding() throws {
    let card = accountCard()

    #expect(try JSONCoding.decode(Card.self, from: try JSONCoding.encode(card)) == card)
  }
}

@Suite struct AlwaysAllowCards {
  @Test func aPermissionRequestKeepsItsSuggestions() throws {
    let suggestions = try #require(try eventFixture("write-restart")["permission_suggestions"])

    #expect(try writeRestartCard(restarted: false).permissionSuggestions == suggestions)
  }

  @Test func aRestartKeepsTheSuggestions() throws {
    let held = try writeRestartCard(restarted: false)

    #expect(try writeRestartCard().permissionSuggestions == held.permissionSuggestions)
  }

  @Test func aRequestWithoutSuggestionsLeavesThemNil() {
    #expect(facts(permissionTurn()).cards[0].permissionSuggestions == nil)
  }

  @Test func aCardWithSuggestionsSurvivesEncoding() throws {
    let card = try writeRestartCard(restarted: false)

    #expect(try JSONCoding.decode(Card.self, from: try JSONCoding.encode(card)) == card)
  }

  /// An sbd from before the field sends cards without it.
  @Test func aCardWithoutTheSuggestionsKeyDecodes() throws {
    let card = try writeRestartCard(restarted: false)
    var fields = try #require(JSON.parse(try JSONCoding.encode(card))?.object)
    try #require(fields["permissionSuggestions"] != nil)
    fields["permissionSuggestions"] = nil
    var expected = card
    expected.permissionSuggestions = nil

    let decoded = try JSONCoding.decode(Card.self, from: JSON.object(fields).text)

    #expect(decoded == expected)
  }
}

/// The events that end a turn, plus sbd's own `idle`. None of them closes an `mcp` card.
let mcpCardSurvivors = turnEnds + [event("idle", 4)]

@Suite struct MCPCards {
  @Test func anMCPRequestEventOpensAnMCPCard() throws {
    let cards = facts([mcpRequestEvent()]).cards

    let card = try #require(cards.first)
    #expect(cards.count == 1)
    #expect(card.id == 9)
    #expect(card.session == "s1")
    #expect(card.kind == .mcp)
    #expect(card.mcpRequest == MCPServerRequest(servers: ["grafana"], reason: "Read the deploy dashboards."))
  }

  @Test(arguments: ["allowed", "denied"]) func mcpDecidedClosesItsCard(_ decision: String) {
    #expect(facts([mcpRequestEvent(), mcpDecidedEvent(9, decision)]).cards.isEmpty)
  }

  @Test func mcpDecidedForAnotherCardLeavesTheCard() {
    #expect(facts([mcpRequestEvent(), mcpDecidedEvent(99, "allowed")]).cards.map(\.id) == [9])
  }

  @Test func mcpDecidedClosesOnlyItsOwnCard() {
    let f = facts([mcpRequestEvent(id: 9), mcpRequestEvent(id: 11, t: 12), mcpDecidedEvent(9, "denied")])

    #expect(f.cards.map(\.id) == [11])
  }

  /// A `send_decided` that names the card is not the decision that closes it.
  @Test func anotherKindOfDecisionLeavesTheCard() {
    let f = facts([mcpRequestEvent(), sendDecided(9, "sent")])

    #expect(f.cards.map(\.id) == [9])
  }

  /// An `mcp_decided` that names a send card is not the decision that closes it.
  @Test func anMCPDecisionLeavesAnotherKindOfCard() {
    let f = facts([sendPending(), mcpDecidedEvent(7, "allowed")])

    #expect(f.cards.map(\.id) == [7])
  }

  @Test(arguments: mcpCardSurvivors) func anMCPCardSurvivesTheEndOfTheTurn(_ end: Event) {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), mcpRequestEvent(), end])

    #expect(f.cards.map(\.id) == [9])
  }

  @Test(
    arguments: ["PostToolUse", "PostToolUseFailure"],
    [
      tool("request_mcp_server", [:]),
      tool("mcp__switchboard__request_mcp_server", ["names": ["grafana"], "reason": "Read the deploy dashboards."]),
    ])
  func anMCPCardSurvivesItsToolCallFinishing(_ kind: String, _ call: [String: JSON]) {
    let f = facts([mcpRequestEvent(), event(kind, 11, call)])

    #expect(f.cards.map(\.id) == [9])
  }

  @Test func theEndOfTheTurnRemovesAPermissionCardAndKeepsAnMCPCard() {
    let f = facts(permissionTurn() + [mcpRequestEvent(), event("Stop", 11, ["last_assistant_message": "ok"])])

    #expect(f.cards.map(\.kind) == [.mcp])
  }

  @Test func theNextSessionStartKeepsAnMCPCard() {
    let f = facts([mcpRequestEvent(), event("SessionStart", 11)])

    #expect(f.cards.map(\.id) == [9])
  }

  /// The held requests end with sbd, but a request waits in the event log.
  @Test func aRestartOfSbdKeepsAnMCPCard() {
    var replay = SessionReplay.replaying(fetchTurn() + [mcpRequestEvent()], session: session())

    replay.restarted()

    #expect(replay.facts.cards.map(\.id) == [9])
    #expect(replay.facts.cards.first?.hookClosed == false)
  }

  @Test func replayingTheLogRebuildsAnOpenCard() {
    let replay = SessionReplay.replaying([mcpRequestEvent(), event("Stop", 11)], session: session())

    #expect(replay.facts.cards.map(\.kind) == [.mcp])
  }

  @Test func replayingTheLogWithTheDecisionLeavesNoCard() {
    let replay = SessionReplay.replaying(
      [mcpRequestEvent(), event("Stop", 11), mcpDecidedEvent(9, "allowed", servers: ["grafana"])], session: session())

    #expect(replay.facts.cards.isEmpty)
  }

  @Test func anMCPCardOutlivesTheTurn() {
    #expect(mcpCard().outlivesTurn)
  }

  @Test func anMCPCardIsNotFindable() {
    let card = mcpCard()

    #expect(!card.findable)
    #expect(!DialogWatch.watches(card))
  }

  @Test(arguments: AllowExtra.allCases) func anMCPCardOffersNoExtra(_ extra: AllowExtra) {
    #expect(!mcpCard().offers(extra))
  }

  @Test func anOpenMCPCardNeedsYouWithItsSummary() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), mcpRequestEvent(), event("Stop", 11)])

    let verdict = Attention.evaluate(session(), f, now: 12)

    #expect(verdict.state == .needsYou)
    #expect(verdict.reason == "add grafana to this conversation")
  }

  @Test func theReasonOfAnAllRequestSaysEveryServer() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), mcpRequestEvent(nil), event("Stop", 11)])

    #expect(Attention.evaluate(session(), f, now: 12).reason == "load every MCP server in this conversation")
  }

  @Test func theReasonLeavesOnceTheCardCloses() {
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), mcpRequestEvent(), event("Stop", 11),
      mcpDecidedEvent(9, "denied"),
    ])

    #expect(Attention.evaluate(session(), f, now: 22).reason != "add grafana to this conversation")
  }

  @Test func anMCPCardIsAnApprovalWithAllowRecommendedAndDeny() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), mcpRequestEvent(), event("Stop", 11)])

    let triage = item(f, now: 12)

    #expect(triage?.source == .card)
    #expect(triage?.kind == .approval)
    #expect(triage?.ref == "card:9")
    #expect(triage?.options.map(\.label) == ["Allow", "Deny"])
    #expect(triage?.options.map(\.action) == [.allow, .deny])
    #expect(triage?.options.first?.recommended == true)
  }
}
