import Foundation
import Testing

@testable import SwitchboardCore

private let window = UnconfirmedPastes.windowMs
private let message = "keep this session"

/// One event of a session's log: its time, its kind, and its data.
struct PasteLogStep: Sendable {
  var t: Int64
  var kind: String
  var data: JSON

  init(_ t: Int64, _ kind: String, _ data: JSON = [:]) {
    self.t = t
    self.kind = kind
    self.data = data
  }

  static func pasting(_ t: Int64, _ text: String = message) -> PasteLogStep {
    PasteLogStep(t, "pasting", ["text": .string(text)])
  }
  static func delivered(_ t: Int64, _ text: String = message) -> PasteLogStep {
    PasteLogStep(t, "delivered", ["text": .string(text)])
  }
  static func requeued(_ t: Int64, _ text: String = message) -> PasteLogStep {
    PasteLogStep(t, "requeued", ["text": .string(text)])
  }
  static func prompt(_ t: Int64, _ text: String = "another prompt") -> PasteLogStep {
    PasteLogStep(t, "UserPromptSubmit", ["prompt": .string(text)])
  }
  static func stop(_ t: Int64) -> PasteLogStep { PasteLogStep(t, "Stop", ["last_assistant_message": "Done."]) }
}

/// The log's events, with the ids 1, 2, 3, and so on. A card has the id of the event that opened it.
private func eventLog(_ steps: [PasteLogStep]) -> [Event] {
  steps.enumerated().map { Event(id: Int64($0 + 1), session: "s1", t: $1.t, kind: $1.kind, data: $1.data) }
}

/// Folds the events in as sbd does while it runs. Each one arrives `late` ms after its own time.
private func fold(_ steps: [PasteLogStep], late: Int64 = 0) -> UnconfirmedPastes {
  var facts = SessionFacts()
  var pastes = UnconfirmedPastes()
  for event in eventLog(steps) { pastes.apply(event, with: &facts, now: event.t + late) }
  return pastes
}

private func times(_ pastes: UnconfirmedPastes) -> [Int64] { pastes.pastes.map(\.since) }

/// The event of a read of the rollout that confirmed the paste of `text` from `at`, and that reached a
/// turn end at byte `readTo`.
private func taken(_ t: Int64, _ text: String = message, at: Int64, readTo: Int) -> PasteLogStep {
  PasteLogStep(
    t, UnconfirmedPastes.takenEvent,
    [
      "text": .string(text), "at": .number(Double(at)), "read_to": .number(Double(readTo)),
    ])
}

/// Pastes in the list, the rollout's user messages in order, and the index of the newest paste that they confirm.
struct RolloutMessagesRow: Sendable, CustomTestStringConvertible {
  var testDescription: String
  var pastes: [UnconfirmedPastes.Paste]
  var messages: [CodexRollout.UserMessage]
  var taken: Int?

  init(_ name: String, _ pastes: [UnconfirmedPastes.Paste], _ messages: [CodexRollout.UserMessage], taken: Int?) {
    testDescription = name
    self.pastes = pastes
    self.messages = messages
    self.taken = taken
  }
}

private func paste(_ text: String, at: Int64 = 1_000, offset: UInt64 = 500) -> UnconfirmedPastes.Paste {
  UnconfirmedPastes.Paste(text: text, at: at, since: at, offset: offset)
}

private func userMessage(_ text: String, start: UInt64 = 600, t: Int64? = 2_000) -> CodexRollout.UserMessage {
  CodexRollout.UserMessage(text: text, start: start, t: t)
}

private let rolloutMessages = [
  RolloutMessagesRow("a message before the measured size", [paste("ok")], [userMessage("ok", start: 499)], taken: nil),
  RolloutMessagesRow("a message at the measured size", [paste("ok")], [userMessage("ok", start: 500)], taken: 0),
  RolloutMessagesRow(
    "a message older than the paste, past the measured size", [paste("ok")], [userMessage("ok", t: 999)], taken: nil),
  RolloutMessagesRow("a message as old as the paste", [paste("ok")], [userMessage("ok", t: 1_000)], taken: 0),
  RolloutMessagesRow(
    "a message without a time, past the measured size", [paste("ok")], [userMessage("ok", t: nil)], taken: nil),
  RolloutMessagesRow(
    "a message without a time, for the newer of two pastes, which alone has a measured size",
    [paste("ok", offset: 0), paste("ok", at: 1_500)], [userMessage("ok", t: nil)], taken: nil),
  RolloutMessagesRow(
    "a message without a time, and no measured size", [paste("ok", offset: 0)], [userMessage("ok", t: nil)],
    taken: nil),
  RolloutMessagesRow(
    "an older message, and no measured size", [paste("ok", offset: 0)], [userMessage("ok", start: 0, t: 999)],
    taken: nil),
  RolloutMessagesRow(
    "a newer message, and no measured size", [paste("ok", offset: 0)], [userMessage("ok", start: 0)], taken: 0),
  RolloutMessagesRow("a paste without text", [paste(" ")], [userMessage(" ")], taken: nil),
  RolloutMessagesRow("another text", [paste("ok")], [userMessage("ok, and rebase too")], taken: nil),
  RolloutMessagesRow("white space around the message", [paste("ok")], [userMessage(" ok\n")], taken: 0),
  RolloutMessagesRow("white space around the paste", [paste(" ok\n")], [userMessage("ok")], taken: 0),
  RolloutMessagesRow(
    "two pastes that differ in white space, and one message", [paste("ok"), paste(" ok ")], [userMessage("ok")],
    taken: 0),
  RolloutMessagesRow(
    "two pastes with the same text, and two messages", [paste("ok"), paste("ok")],
    [userMessage("ok"), userMessage("ok", start: 700)], taken: 1),
  RolloutMessagesRow(
    "the message of the second paste, then the text of the first", [paste("A"), paste("B")],
    [userMessage("B"), userMessage("A", start: 700)], taken: 1),
  RolloutMessagesRow(
    "A, B, A, and the messages of the first two", [paste("A"), paste("B"), paste("A")],
    [userMessage("A"), userMessage("B", start: 700)], taken: 1),
]

/// A paste, what the log holds after it, and what a restart of sbd at 40 s finds.
struct RestartRow: Sendable, CustomTestStringConvertible {
  var testDescription: String
  var pasted: Int64 = 1_000
  /// The event with which the agent ended, if the log holds one.
  var exit: PasteLogStep?
  /// When the log holds a SessionStart after that event, if it does.
  var started: Int64?
  /// When sbd records `delivery_unknown` for the paste, if it does.
  var outcome: Int64?
  var agentMayRun = false
  var waits: Bool
}

private let exited = PasteLogStep(2_000, "exited")

private let restarts = [
  RestartRow(testDescription: "an exit, and the outcome at the restart", exit: exited, outcome: 39_999, waits: false),
  RestartRow(
    testDescription: "an exit, and a host's outcome after the restart", exit: exited, outcome: 70_000, waits: false),
  RestartRow(
    testDescription: "an exit in the log, and an agent that may run", exit: exited, outcome: 39_999, agentMayRun: true,
    waits: true),
  RestartRow(testDescription: "no exit in the log, and the outcome at the restart", outcome: 39_999, waits: true),
  RestartRow(
    testDescription: "no exit in the log, and a host's outcome after the restart", outcome: 70_000, waits: true),
  RestartRow(testDescription: "no exit and no outcome, long after the paste", waits: false),
  RestartRow(
    testDescription: "a /clear whose SessionStart sbd missed, inside the paste's time", pasted: 38_000,
    exit: PasteLogStep(38_500, "SessionEnd", ["reason": "clear"]), waits: true),
  RestartRow(
    testDescription: "a /clear whose SessionStart sbd missed, and the outcome at the restart",
    exit: PasteLogStep(2_000, "SessionEnd", ["reason": "clear"]), outcome: 39_999, waits: true),
  RestartRow(
    testDescription: "an exit and a new SessionStart, and a host's outcome after the restart", exit: exited,
    started: 2_500, outcome: 70_000, waits: true),
  RestartRow(
    testDescription: "a /clear and its SessionStart, and the outcome at the restart",
    exit: PasteLogStep(2_000, "SessionEnd", ["reason": "clear"]), started: 2_500, outcome: 39_999, waits: true),
  RestartRow(
    testDescription: "an exit before the paste started", pasted: 3_000, exit: PasteLogStep(2_000, "exited"),
    outcome: 39_999, waits: true),
]

/// The payload of a UserPromptSubmit that does not submit the pasted message "ok".
private let promptsThatAreNotTheMessage: [Named<JSON>] = [
  Named("a subagent's prompt", ["prompt": "ok", "agent_id": "agent-1"]),
  Named("a hook without a prompt", [:]),
  Named("a prompt that is no string", ["prompt": 5]),
  Named("a prompt with the plan command", ["prompt": "/plan ok"]),
  Named("a longer prompt", ["prompt": "ok, and rebase too"]),
]

/// The log of a paste, another turn, and the answer to that turn's permission card.
private func cardHistory(_ answer: JSON, turnRan: Bool) -> [PasteLogStep] {
  let opened: [PasteLogStep] =
    [.pasting(1_000), .prompt(2_000)] + (turnRan ? [] : [.stop(3_000)])
    + [PasteLogStep(4_000, "PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "make test"]])]
  let card: JSON = ["card": .number(Double(opened.count))]
  return opened + [
    PasteLogStep(50_000, "answered", .object((card.object ?? [:]).merging(answer.object ?? [:]) { $1 }))
  ]
}

/// The rules that keep a pasted message in the list until claude submits it (#1157, #1189).
@Suite struct UnconfirmedPasteRulesTests {
  // MARK: Adding

  @Test func aPasteCountsFromTheTimeThatTheCallerGives() {
    let pastes = fold([.pasting(1_000)], late: 700)

    #expect(pastes.texts == [message])
    #expect(times(pastes) == [1_700])
  }

  @Test func aPasteKeepsTheFullTextWithItsImagePaths() {
    let text = "look at this\n/tmp/sb/attachments/s1/shot0.png"

    #expect(fold([.pasting(1_000, text)]).texts == [text])
  }

  @Test(arguments: ["/compact", "/compact keep the plan", "/clear"])
  func aBuiltInCommandAddsNoPaste(_ command: String) {
    #expect(fold([.pasting(1_000, command), .delivered(1_100, command)]).texts.isEmpty)
  }

  @Test func aSkillCommandAddsAPaste() {
    #expect(fold([.pasting(1_000, "/code-review")]).texts == ["/code-review"])
  }

  @Test func theListLeavesTheFactsAsTheEventsAloneMakeThem() {
    let events = eventLog([
      .pasting(1_000), .delivered(1_100), .prompt(2_000), .stop(3_000), .prompt(4_000, message), .stop(5_000),
    ])
    var folded = SessionFacts()
    var pastes = UnconfirmedPastes()

    for event in events { pastes.apply(event, with: &folded, now: event.t + 5) }

    #expect(folded == facts(events))
  }

  // MARK: The window

  @Test func aPasteWaitsUntilItsWindowEnds() {
    let pastes = fold([.pasting(1_000)])

    #expect(pastes.waits(now: 1_000 + window - 1))
    #expect(!pastes.waits(now: 1_000 + window))
  }

  @Test func anEmptyListDoesNotWait() {
    #expect(!UnconfirmedPastes().waits(now: 0))
  }

  @Test func onePasteInsideItsWindowIsEnough() {
    let pastes = fold([.prompt(500), .pasting(1_000, "old"), .pasting(60_000, "new")])

    #expect(pastes.texts == ["old", "new"])
    #expect(pastes.waits(now: 60_001))
  }

  // MARK: Confirmation

  @Test func itsOwnPromptRemovesThePaste() {
    #expect(fold([.pasting(1_000), .delivered(1_100), .prompt(2_000, message)]).texts.isEmpty)
  }

  @Test func anotherPromptRemovesNoPaste() {
    let pastes = fold([.pasting(1_000), .delivered(1_100), .prompt(2_000)])

    #expect(pastes.texts == [message])
    #expect(times(pastes) == [1_100])
  }

  @Test func aPromptRemovesTheOlderPastesToo() {
    let pastes = fold([
      .pasting(1_000, "first"), .pasting(2_000, "second"), .pasting(3_000, "third"), .prompt(4_000, "second"),
    ])

    #expect(pastes.texts == ["third"])
  }

  @Test func aPromptRemovesTheOldestOfTwoPastesWithTheSameText() {
    let pastes = fold([.pasting(1_000), .pasting(2_000), .prompt(3_000, message)])

    #expect(pastes.texts == [message])
    #expect(times(pastes) == [2_000])
  }

  @Test(arguments: promptsThatAreNotTheMessage)
  func aPromptThatIsNotTheMessageRemovesNoPaste(_ prompt: Named<JSON>) {
    #expect(fold([.pasting(1_000, "ok"), PasteLogStep(2_000, "UserPromptSubmit", prompt.value)]).texts == ["ok"])
  }

  /// claude shows `[Image #n]` where the paste typed a path, and a user can type that mark.
  @Test(arguments: ["look", "look [Image #1]", "look\n[Image #1]", "[Image #1]", ""])
  func noPromptRemovesAPasteWithAnImage(_ prompt: String) {
    let text = "look\n/tmp/sb/attachments/s1/shot0.png"

    #expect(fold([.pasting(1_000, text), .prompt(2_000, prompt)]).texts == [text])
  }

  // MARK: The end of a paste

  @Test func deliveredStartsOnlyTheNewestPasteWithItsTextAgain() {
    let pastes = fold([
      .pasting(1_000), .pasting(2_000), .pasting(3_000, "another message"), .delivered(5_000),
    ])

    #expect(pastes.texts == [message, message, "another message"])
    #expect(times(pastes) == [1_000, 5_000, 3_000])
  }

  @Test func deliveredAfterItsOwnPromptAddsNothing() {
    #expect(fold([.pasting(1_000), .prompt(1_500, message), .delivered(2_000)]).texts.isEmpty)
  }

  /// The prompt took the older of the two. One record still stands for the text, whichever paste `delivered` names.
  @Test func deliveredAfterItsOwnPromptLeavesTheOtherPasteWithTheSameText() {
    let pastes = fold([.pasting(1_000), .pasting(2_000), .prompt(2_500, message), .delivered(3_000)])

    #expect(pastes.texts == [message])
    #expect(times(pastes) == [3_000])
  }

  @Test func requeuedRemovesOnlyTheNewestPasteWithItsText() {
    let pastes = fold([
      .pasting(1_000), .pasting(2_000), .pasting(3_000, "another message"), .requeued(4_000),
    ])

    #expect(pastes.texts == [message, "another message"])
    #expect(times(pastes) == [1_000, 3_000])
  }

  /// tmux can fail a paste after claude read it.
  @Test func thePromptOfAPasteThatTmuxFailedRemovesNoOtherPaste() {
    #expect(
      fold([.pasting(1_000, "first"), .pasting(2_000), .requeued(3_000), .prompt(4_000, message)]).texts == ["first"])
  }

  @Test func aPasteThatIsTriedAgainHasOneRecord() {
    let pastes = fold([.pasting(1_000), .requeued(1_500), .pasting(3_000), .delivered(3_100)])

    #expect(pastes.texts == [message])
    #expect(times(pastes) == [3_100])
  }

  @Test(arguments: ["delivered", "requeued"])
  func theEndOfAPasteThatTheListLacksChangesNothing(_ kind: String) {
    let pastes = fold([.pasting(1_000), PasteLogStep(2_000, kind, ["text": "another message"])])

    #expect(pastes.texts == [message])
    #expect(times(pastes) == [1_000])
  }

  /// sbd can't tell whether claude got the message, so claude may hold it.
  @Test func anUnknownDeliveryLeavesThePaste() {
    #expect(
      fold([.pasting(1_000), PasteLogStep(2_000, "delivery_unknown", ["text": .string(message)])]).texts == [message])
  }

  // MARK: Confirmation by the rollout

  /// The read gave every message before its turn end to a paste or to none. So each paste that is left needs a message
  /// past that end.
  @Test func theRolloutRemovesThePasteAndTheOlderOnes() {
    let read = taken(4_000, at: 2_000, readTo: 900)

    let pastes = fold([.pasting(1_000, "first"), .pasting(2_000), .pasting(3_000, "third"), read])

    #expect(pastes.texts == ["third"])
    #expect(pastes.pastes.map(\.offset) == [900])
    #expect(fold([.pasting(1_000, "first"), read]).texts == ["first"])
    #expect(fold([.pasting(1_000), .pasting(2_000), read]).texts.isEmpty, "the event names the newer of the two")
  }

  @Test(arguments: rolloutMessages) func eachMessageOfTheRolloutConfirmsAtMostOnePaste(_ row: RolloutMessagesRow) {
    let taken = UnconfirmedPastes(row.pastes).newestTaken(by: row.messages) { $0 }

    #expect(taken == row.taken.map { row.pastes[$0] })
  }

  /// A prompt with the paste's text and the paths of its images is that paste, as when claude attached no image.
  @Test func aPromptWithThePathsOfThePastesImagesConfirmsIt() {
    let text = "inspect\n/tmp/sb/attachments/s1/shot0.png"

    #expect(fold([.pasting(1_000, text), .prompt(2_000, text)]).texts.isEmpty)
  }

  /// A read that confirms an older paste moves the offset of one whose size sbd could not measure. That shows nothing
  /// about a message without a time.
  @Test func aMessageWithoutATimeConfirmsNoPasteAfterAReadMovedItsOffset() {
    let pastes = fold([.pasting(1_000, "A"), .pasting(2_000, "B"), taken(3_000, "A", at: 1_000, readTo: 300)])

    #expect(pastes.pastes.map(\.offset) == [300])
    #expect(pastes.newestTaken(by: [userMessage("B", start: 400, t: nil)]) { $0 } == nil)
  }

  // MARK: The agent's exit

  /// An agent that exited after the paste started submits nothing, so the paste's outcome gives it no time. sbd
  /// records that outcome when it starts, or later for a host. A restart shortens no time.
  @Test(arguments: restarts) func aRestartGivesNoTimeToAPasteWhoseAgentExited(_ row: RestartRow) {
    var facts = SessionFacts()
    var pastes = UnconfirmedPastes()
    let restart = 40_000 as Int64
    var steps: [PasteLogStep] = [.pasting(row.pasted)]
    if let exit = row.exit { steps.append(exit) }
    if let started = row.started { steps.append(PasteLogStep(started, "SessionStart", ["source": "clear"])) }
    steps.sort { $0.t < $1.t }
    for event in eventLog(steps) { pastes.apply(event, with: &facts, now: event.t) }
    let outcome = row.outcome.map { eventLog([PasteLogStep($0, "delivery_unknown", ["text": .string(message)])])[0] }

    if let outcome, outcome.t < restart { pastes.apply(outcome, with: &facts, now: outcome.t) }
    pastes.sbdRestarted(now: restart, agentMayRun: row.agentMayRun)
    if let outcome, outcome.t > restart { pastes.apply(outcome, with: &facts, now: outcome.t) }

    #expect(pastes.waits(now: max(restart, row.outcome ?? 0) + 1) == row.waits)
    #expect(pastes.texts == [message])
  }

  /// The restart is not in the log. The newer paste holds the session for the older one, so only the count differs.
  @Test func aPasteAfterARestartKeepsAnOlderOneThatAReplayDrops() {
    let steps: [PasteLogStep] = [.stop(500), .pasting(1_000, "A"), .delivered(1_100, "A"), .pasting(32_000, "B")]
    var facts = SessionFacts()
    var live = UnconfirmedPastes()

    for event in eventLog(steps) {
      if event.t == 32_000 { live.sbdRestarted(now: 31_000, agentMayRun: true) }
      live.apply(event, with: &facts, now: event.t)
    }

    #expect(live.texts == ["A", "B"])
    #expect(fold(steps).texts == ["B"])
  }

  // MARK: Launches

  @Test(arguments: ["started", "resumed"]) func aLaunchEmptiesTheList(_ kind: String) {
    #expect(fold([.pasting(1_000, "first"), .pasting(2_000), PasteLogStep(3_000, kind)]).texts.isEmpty)
  }

  @Test func aPasteAfterALaunchStays() {
    #expect(fold([.pasting(1_000, "first"), PasteLogStep(2_000, "resumed"), .pasting(3_000)]).texts == [message])
  }

  // MARK: The end of a turn

  /// Claude Code sends no Stop after it blocks a prompt.
  @Test func aBlockedSkillPromptStartsTheWindowAgain() {
    let blocked = PasteLogStep(50_000, "skill_blocked", ["via": "prompt"])

    #expect(times(fold([.pasting(1_000), .prompt(2_000, "/ship"), blocked])) == [50_000])
  }

  /// A host's hook carries the time at which it ran there.
  @Test func aLateTurnEndCountsFromWhenItArrives() {
    var facts = SessionFacts()
    var pastes = UnconfirmedPastes()
    let events = eventLog([.pasting(10_000), .prompt(11_000), .stop(9_000)])
    for event in events.dropLast() { pastes.apply(event, with: &facts, now: event.t) }

    pastes.apply(events[2], with: &facts, now: 60_000)

    #expect(times(pastes) == [60_000])
  }

  // MARK: Dropping the pastes whose window ended

  @Test func aNewPasteToAnIdleSessionDropsThePastesWhoseWindowEnded() {
    let pastes = fold([
      .stop(500), .pasting(1_000, "ended"), .pasting(1_001, "open"), .pasting(1_000 + window, "new"),
    ])

    #expect(pastes.texts == ["open", "new"])
  }

  /// claude submits none of them before the turn ends.
  @Test func aNewPasteDuringATurnDropsNoPaste() {
    #expect(fold([.prompt(500), .pasting(1_000, "ended"), .pasting(90_000, "new")]).texts == ["ended", "new"])
  }

  /// The next end of a turn can still show that claude held the message.
  @Test func timeAloneDropsNoPaste() {
    let later = 1_000 + 100 * window
    let pastes = fold([.pasting(1_000), PasteLogStep(later, "note", ["text": "a note"]), .stop(later + 1)])

    #expect(pastes.texts == [message])
    #expect(pastes.waits(now: later + 2))
  }

  @Test func aBuiltInCommandDropsNoPaste() {
    #expect(fold([.pasting(1_000), .pasting(90_000, "/compact")]).texts == [message])
  }

  /// sbd can't see that a turn runs in a codex without hooks, so an old paste may still wait behind one.
  @Test func aNewPasteToACodexWithoutHooksDropsNoPaste() {
    let pastes = fold([
      PasteLogStep(500, "started"), .pasting(1_000, "ended"), PasteLogStep(16_000, "hooks-missing"),
      .pasting(90_000, "new"),
    ])

    #expect(pastes.texts == ["ended", "new"])
  }

  // MARK: A restart of sbd

  private static func history(_ name: String, _ steps: [PasteLogStep]) -> Named<[PasteLogStep]> { Named(name, steps) }

  /// Logs whose list is not empty after at least one event.
  private static let histories: [Named<[PasteLogStep]>] =
    [
      history("its own prompt", [.pasting(1_000), .delivered(1_100), .prompt(2_000, message), .stop(3_000)]),
      history("another prompt", [.pasting(1_000), .delivered(1_100), .prompt(2_000), .stop(30_000)]),
      history(
        "two pastes with the same text",
        [
          .pasting(1_000), .delivered(1_100), .pasting(2_000), .delivered(2_100), .prompt(3_000, message),
          .stop(30_000), .prompt(31_000, message), .stop(32_000),
        ]),
      history("a failed paste", [.pasting(1_000), .requeued(1_500), .pasting(3_000), .delivered(3_100)]),
      history(
        "its own prompt before delivered",
        [.pasting(1_000, "first"), .pasting(2_000), .prompt(2_050, "first"), .delivered(2_100, "first")]),
      history(
        "delivered after the prompt of the same text",
        [.pasting(1_000), .pasting(2_000), .prompt(2_050, message), .delivered(2_100)]),
      history(
        "an unknown delivery",
        [
          .pasting(1_000), PasteLogStep(2_000, "delivery_unknown", ["text": .string(message)]), .prompt(3_000),
          .stop(30_000),
        ]),
      history("a denial that ends the turn", cardHistory(["behavior": "deny"], turnRan: true)),
      history("a denial of a turn whose start sbd missed", cardHistory(["behavior": "deny"], turnRan: false)),
      history("an interrupt", cardHistory(["interrupted": true], turnRan: true)),
      history(
        "a subagent's Stop",
        [.pasting(1_000), .prompt(2_000), PasteLogStep(3_000, "Stop", ["agent_id": "agent-1"]), .stop(30_000)]),
      history(
        "/clear",
        [.pasting(1_000), .prompt(2_000), PasteLogStep(30_000, "SessionEnd", ["reason": "clear"]), .stop(31_000)]),
      history("an exit", [.pasting(1_000), .prompt(2_000), PasteLogStep(30_000, "SessionEnd", ["reason": "other"])]),
      history(
        "a relaunch",
        [.pasting(1_000), PasteLogStep(2_000, "exited"), PasteLogStep(3_000, "resumed"), .pasting(4_000, "next")]),
      history("a built-in command", [.pasting(1_000), .pasting(2_000, "/compact"), .delivered(2_100, "/compact")]),
      history(
        "an image",
        [.pasting(1_000, "look\n/tmp/sb/attachments/s1/shot0.png"), .prompt(2_000, "look\n[Image #1]"), .stop(3_000)]),
      history("a host's hook with an older time", [.pasting(10_000), .prompt(11_000), .stop(9_000)]),
      history(
        "a paste after a window ended",
        [.stop(500), .pasting(1_000, "ended"), .pasting(90_000, "new"), .delivered(90_100)]),
      history(
        "a codex without hooks",
        [
          PasteLogStep(500, "started"), .pasting(1_000, "ended"), PasteLogStep(16_000, "hooks-missing"),
          .pasting(90_000, "new"),
          PasteLogStep(91_000, "rollout-turn-ended"),
        ]),
      history(
        "a paste that the rollout confirms",
        [
          PasteLogStep(500, "started"), PasteLogStep(16_000, "hooks-missing"), .pasting(20_000), .pasting(31_000),
          taken(40_000, at: 20_000, readTo: 900),
        ]),
    ]

  /// sbd reads a snapshot as JSON and applies the events after it.
  @Test(arguments: histories) func aSnapshotAndItsTailBuildTheListOfAFullReplay(_ history: Named<[PasteLogStep]>) throws
  {
    let events = eventLog(history.value)
    let full = SessionReplay.replaying(events, session: session())
    var saved: [Int] = []

    for cut in 0...events.count {
      let head = SessionReplay.replaying(Array(events[..<cut]), session: session())
      var replay = try JSONCoding.decode(SessionReplay.self, from: JSONCoding.encode(head))
      saved.append(replay.unconfirmedPastes.pastes.count)
      for event in events[cut...] { replay.apply(event, session: session()) }

      #expect(replay == full, "a snapshot after \(cut) events")
    }

    #expect(saved.contains { $0 > 0 }, "no snapshot held a paste")
  }

  @Test func aReplayCountsAPasteFromTheTimeOfItsEvent() {
    let replay = SessionReplay.replaying(eventLog([.pasting(1_000), .delivered(1_200)]), session: session())

    #expect(times(replay.unconfirmedPastes) == [1_200])
  }

  /// `restarted` ends each held request, which changes no paste.
  @Test func theStepAfterAReplayKeepsTheList() {
    var replay = SessionReplay.replaying(eventLog([.pasting(1_000), .prompt(2_000)]), session: session())

    replay.restarted()

    #expect(replay.unconfirmedPastes.texts == [message])
  }
}

/// A log with pastes of "Go on", and the starts of the pastes that stay in the list.
struct LatePromptPasteRow: Sendable, CustomTestStringConvertible {
  var testDescription: String
  var steps: [PasteLogStep]
  var left: [Int64]

  init(_ name: String, _ steps: [PasteLogStep], left: [Int64]) {
    testDescription = name
    self.steps = steps
    self.left = left
  }
}

private let goOn = "Go on"
private let wrapped = "\n\n<pasted_content id=\"a\">\nGo on\n</pasted_content id=\"a\">"

/// A prompt of "Go on" that a host delivered after a newer prompt. Claude ran it at `ranAt`.
private func late(_ t: Int64, ranAt: Int64, _ text: String = goOn) -> PasteLogStep {
  PasteLogStep(
    t, Event.lateHook,
    [
      "hook": ["hook_event_name": "UserPromptSubmit", "prompt": .string(text)],
      Event.raisedFromKey: .number(Double(ranAt)),
    ])
}

private let latePromptPastes = [
  LatePromptPasteRow(
    "the second paste's prompt arrives first, and the second paste started after the late prompt ran (#1424 finding 4)",
    [
      .pasting(1_000, goOn), .prompt(1_500), .stop(1_600), .pasting(2_000, goOn), .prompt(2_500, goOn),
      late(2_600, ranAt: 1_200),
    ], left: []),
  LatePromptPasteRow(
    "a late prompt confirms its own paste and no later one",
    [.pasting(1_000, goOn), .prompt(1_500), .pasting(2_000, goOn), late(2_100, ranAt: 1_200)], left: [2_000]),
  LatePromptPasteRow(
    "the user typed the late prompt before the only paste",
    [.pasting(2_000, goOn), .prompt(2_100), late(2_200, ranAt: 1_200)], left: [2_000]),
  LatePromptPasteRow(
    "the user typed the late prompt before both pastes, and the first paste's prompt arrived",
    [.pasting(1_000, goOn), .pasting(2_000, goOn), .prompt(2_500, goOn), late(2_600, ranAt: 500)], left: [2_000]),
  LatePromptPasteRow(
    "the first paste's prompt arrived before the second paste started",
    [.pasting(1_000, goOn), .prompt(1_200, goOn), .pasting(2_000, goOn), late(2_100, ranAt: 1_100)], left: [2_000]),
  LatePromptPasteRow(
    "the first paste's prompt ran before the second paste started and arrived after it",
    [
      .pasting(1_000, goOn), .pasting(2_000, goOn),
      PasteLogStep(2_100, "UserPromptSubmit", ["prompt": .string(goOn), Event.raisedFromKey: 1_200]),
      late(2_200, ranAt: 1_100),
    ], left: [2_000]),
  LatePromptPasteRow(
    "both pastes started before the late prompt ran, and the newer prompt arrives first",
    [.pasting(1_000, goOn), .pasting(1_100, goOn), .prompt(2_500, goOn), late(2_600, ranAt: 1_200)], left: []),
  LatePromptPasteRow(
    "two newer prompts arrive before the late one of three pastes",
    [
      .pasting(1_000, goOn), .pasting(2_000, goOn), .pasting(3_000, goOn), .prompt(3_500, goOn), .prompt(3_600, goOn),
      late(3_700, ranAt: 1_200),
    ], left: []),
  LatePromptPasteRow(
    "the newest of three pastes' prompts arrives first, and then the other two in order",
    [
      .pasting(1_000, goOn), .pasting(2_000, goOn), .pasting(3_000, goOn), .prompt(3_500, goOn),
      late(3_600, ranAt: 1_200), late(3_700, ranAt: 2_500),
    ], left: []),
  LatePromptPasteRow(
    "the newest of three pastes' prompts arrives first, and then the other two newest first",
    [
      .pasting(1_000, goOn), .pasting(2_000, goOn), .pasting(3_000, goOn), .prompt(3_500, goOn),
      late(3_600, ranAt: 2_500), late(3_700, ranAt: 1_200),
    ], left: []),
  LatePromptPasteRow(
    "a third paste from after the newer prompt stays",
    [
      .pasting(1_000, goOn), .pasting(2_000, goOn), .prompt(2_500, goOn), .pasting(3_000, goOn),
      late(3_100, ranAt: 1_200),
    ], left: [3_000]),
  LatePromptPasteRow(
    "two late prompts arrive newest first",
    [
      .pasting(1_000, goOn), .pasting(1_100, goOn), .prompt(3_000), late(3_100, ranAt: 1_200),
      late(3_200, ranAt: 1_050),
    ], left: []),
  LatePromptPasteRow(
    "sbd's clock went back between the two pastes",
    [.pasting(2_000, goOn), .pasting(1_000, goOn), .prompt(2_500, goOn), late(2_600, ranAt: 1_500)], left: []),
  LatePromptPasteRow(
    "the older paste holds the text that claude puts around a pasted prompt",
    [.pasting(1_000, wrapped), .pasting(2_000, goOn), .prompt(2_500, wrapped), late(2_600, ranAt: 1_500)],
    left: [2_000]),
  LatePromptPasteRow(
    "a late prompt with another text",
    [.pasting(1_000, goOn), .prompt(1_500), late(1_600, ranAt: 1_200, "Stop")], left: [1_000]),
]

@Suite struct LatePromptPasteTests {
  /// Prompts with one text confirm as many pastes of that text as there are prompts, in any order of arrival. A late
  /// prompt confirms none when no paste of its text started before it ran.
  @Test(arguments: latePromptPastes) func aLatePromptConfirmsAPasteThatStartedBeforeItRan(_ row: LatePromptPasteRow) {
    #expect(fold(row.steps).pastes.map(\.at) == row.left)
  }
}
