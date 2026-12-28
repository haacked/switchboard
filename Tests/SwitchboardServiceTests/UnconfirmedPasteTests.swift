import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// These tests never move `Clock`, because it is global to the test process.

private let id = "s1"

/// An idle Codex session "s1". sbd reads no prompt box for Codex, so the stub tmux takes each paste.
///
/// A new paste also sets `inFlight`, which any UserPromptSubmit clears. So a test sends another prompt before it
/// expects the session to wait.
private final class PasteBench {
  let h: FailedRemovalHarness
  var service: Service { h.service }

  init(config: [String: JSON] = [:]) throws {
    h = try FailedRemovalHarness(config: config.merging(["testClock": true]) { $1 })
    // The removal job never gets to its checks and its stop.
    close("hold-removal")
    var s = Session(id: id, name: "self", cwd: try h.folder(), claudeSessionId: "c-\(id)", created: 5)
    s.started = true
    s.agent = .codex
    try h.add(s)
    try send(.hook("SessionStart", ["source": "startup"]))
    try takeTurn("Start.", "p1")
    try #require(notIdle == nil && !dropsMessage)
  }

  func close(_ gate: String) { FileManager.default.createFile(atPath: "\(h.home.path)/\(gate)", contents: nil) }

  func open(_ gate: String) throws { try FileManager.default.removeItem(atPath: "\(h.home.path)/\(gate)") }

  func send(_ step: SelfRemovalStep) throws { try step.reach(service) }

  func takeTurn(_ prompt: String, _ promptId: String) throws {
    try send(.prompt(prompt, promptId))
    try send(.stop(promptId))
  }

  func queuePaste(_ text: String) {
    service.queue.sync { service.paste(id, Service.QueuedMessage(text: text, sent: nil)) }
  }

  /// Waits for the open pastes. No gate may be closed.
  func finishPastes() throws {
    service.pasteQueue.sync {}
    try #require(
      service.queue.sync { service.entries[id]?.pastesOpen == 0 && service.entries[id]?.pending.isEmpty == true })
  }

  func paste(_ text: String) throws {
    queuePaste(text)
    try finishPastes()
  }

  /// Pastes the text and returns while `hold-delivered` keeps the paste from returning.
  func pasteWithoutReturning(_ text: String) throws {
    close("hold-delivered")
    queuePaste(text)
    try #require(
      waitUntil(seconds: 30) {
        service.queue.sync { (try? service.store.events(session: id, kinds: ["pasting"]))?.isEmpty == false }
      })
  }

  func endWindows() {
    service.queue.sync {
      for i in service.entries[id]!.unconfirmedPastes.indices {
        service.entries[id]!.unconfirmedPastes[i].since = nowMs() - Service.inFlightMs - 1
      }
    }
  }

  /// Reads the end of a turn in the rollout, past the size that the last `pasting` event holds.
  func noteRolloutTurnEnd() {
    noteRolloutTurnEnd(at: .max, earlier: nil)
    #expect(service.queue.sync { service.entries[id]?.inFlight == nil })
  }

  /// A read of the rollout whose newest turn end starts at `start`, after a read that reached the one at `earlier`.
  func noteRolloutTurnEnd(at start: UInt64?, earlier: UInt64?, running: Bool = true) {
    let end = { (start: UInt64?) in start.map { CodexRollout.TurnEnd(start: $0, t: nil) } }
    service.queue.sync { service.noteRolloutTurnEnd(id, end(start), earlier: end(earlier), running: running) }
  }

  /// Pastes the text with that many images attached.
  func paste(_ text: String, images: Int) throws {
    let paths = (0..<images).map { "\(h.home.attachmentsFolder(id))/shot\($0).png" }.joined(separator: " ")
    try paste(images == 0 ? text : text.isEmpty ? paths : "\(text)\n\(paths)")
    try #require(service.queue.sync { service.entries[id]?.unconfirmedPastes.map(\.hasImages) } == [images > 0])
  }

  /// Opens a permission card for a call whose PreToolUse sbd missed, and returns the card's id.
  func openPermissionCard() throws -> Int {
    try send(.event("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "make test"]]))
    return Int(try #require(service.queue.sync { service.entries[id]?.facts.cards.last?.id }))
  }

  var turnRunning: Bool { service.queue.sync { service.entries[id]?.facts.turnRunning == true } }

  var unconfirmed: [String]? { service.queue.sync { service.entries[id]?.unconfirmedPastes.map(\.text) } }

  var notIdle: String? { service.queue.sync { service.notIdle(service.entries[id]!)?.description } }

  var dropsMessage: Bool { service.queue.sync { service.removalDropsMessage(service.entries[id]!) } }

  func expectAMessageWaits(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(notIdle == "a message waits for self", comment, sourceLocation: sourceLocation)
    #expect(dropsMessage, comment, sourceLocation: sourceLocation)
  }

  func expectNoMessageWaits(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(notIdle == nil, comment, sourceLocation: sourceLocation)
    #expect(!dropsMessage, comment, sourceLocation: sourceLocation)
  }

  func mayStop(prompts: Int) -> Bool {
    service.queue.sync { service.selfRemovalMayStop(service.entries[id]!, prompts: prompts) }
  }

  func storeSelfRemoval(prompts: Int) throws {
    try service.queue.sync {
      try service.storeSelfRemoval(id, .init(branch: false, remoteBranch: false, prompts: prompts))
    }
  }

  func applyAtTurnEnd() { service.queue.sync { service.applyAtTurnEnd(id, now: nowMs()) } }
}

private let turnEnds: [Named<SelfRemovalStep>] = [
  Named("Stop", .stop("p2")),
  Named("StopFailure", .hook("StopFailure", ["prompt_id": "p2", "error": "server_error"])),
  Named("Interrupt", .hook("Interrupt", [:])),
  Named("the tick's idle check", .event("idle", [:])),
  Named("the SessionEnd of /clear", .hook("SessionEnd", ["reason": "clear"])),
  Named("the SessionEnd of /resume", .hook("SessionEnd", ["reason": "resume"])),
]

/// A pasted message, a prompt that claude submits after it, and whether that prompt is the message.
struct PastePromptRow: Sendable, CustomTestStringConvertible {
  var text: String
  var images = 0
  var prompt: String
  var testDescription: String {
    "\(String(reflecting: prompt)) after \(String(reflecting: text)) with \(images) image(s)"
  }
}

private let promptsOfThePaste = [
  PastePromptRow(text: "ok", prompt: "ok"),
  PastePromptRow(text: "ok", prompt: "ok\n"),
  PastePromptRow(text: "ok\n", prompt: "ok"),
  PastePromptRow(text: "  ok", prompt: "  ok"),
  PastePromptRow(text: "a\n\nb\nc", prompt: wrapped("a\n\nb\nc")),
  PastePromptRow(text: "a\nb\n", prompt: wrapped("a\nb\n")),
  PastePromptRow(text: "  a\nb", prompt: wrapped("  a\nb")),
  PastePromptRow(text: "a <b> </pasted_content>", prompt: wrapped("a <b> </pasted_content>")),
]

/// The form in which Claude Code submits a long paste.
private func wrapped(_ text: String) -> String {
  "\n\n<pasted_content id=\"e6a8\">\n\(text)\n</pasted_content id=\"e6a8\">"
}

private let promptsThatOnlyContainTheMessage =
  ["look at the tokens", "ok, and rebase too", "say ok", "is this ok?", "OK", "/plan ok", " ok", ""].map {
    PastePromptRow(text: "ok", prompt: $0)
  } + [
    PastePromptRow(text: "ok", prompt: "<task-notification>ok</task-notification>"),
    PastePromptRow(text: "ok", prompt: "ok [Image #1]"),
    PastePromptRow(text: "ok", prompt: "ok [Image #1] #later"),
    PastePromptRow(text: "ok", prompt: "ok [Image #oops"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #1] #later"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #1] and more"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #1] [Image"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #]"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #1] [Image #2]"),
    PastePromptRow(text: "ok", images: 2, prompt: "ok [Image #1]"),
    PastePromptRow(text: "", images: 1, prompt: ""),
    PastePromptRow(text: "    review this", prompt: "review this"),
    PastePromptRow(text: "ok", prompt: wrapped("ok, and rebase too")),
    PastePromptRow(text: "ok", prompt: wrapped("say ok")),
    PastePromptRow(text: "ok", prompt: wrapped(" ok")),
    PastePromptRow(text: "ok", prompt: wrapped("ok") + " and more"),
    PastePromptRow(text: "ok", prompt: "look at " + wrapped("ok")),
    PastePromptRow(text: "ok", prompt: "<pasted_content id=\"e6a8\">\nok"),
    PastePromptRow(text: "ok", images: 1, prompt: wrapped("ok")),
    PastePromptRow(text: "Look at this", images: 1, prompt: "Look at this\n[Image #1]"),
    PastePromptRow(text: "Look at this", images: 1, prompt: "Look at this [Image #12] "),
    PastePromptRow(text: "Look at this", images: 2, prompt: "Look at this\n[Image #1] [Image #2]"),
    PastePromptRow(text: "", images: 1, prompt: "[Image #1]"),
    PastePromptRow(text: "a\nb", images: 1, prompt: wrapped("a\nb") + "\n[Image #1]"),
    PastePromptRow(text: "ok", prompt: "\n\n<pasted_content_example>\nok\n</pasted_content_example>"),
    PastePromptRow(
      text: "ok", prompt: "\n\n<pasted_content_example id=\"e6a8\">\nok\n</pasted_content_example id=\"e6a8\">"),
    PastePromptRow(
      text: "ok", prompt: "\n\n<pasted_content id=\"e6a8\" ignore this>\nok\n</pasted_content id=\"e6a8\">"),
    PastePromptRow(text: "ok", prompt: "\n\n<pasted_content id=\"e6a8\">\nok\n</pasted_content id=\"b7c9\">"),
    PastePromptRow(text: "ok", prompt: "\n\n<pasted_content id=\"\">\nok\n</pasted_content id=\"\">"),
    PastePromptRow(text: "ok", prompt: "<pasted_content>ok</pasted_content>"),
    PastePromptRow(text: "ok", prompt: "ok\u{00A0}"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #\u{0661}]"),
    PastePromptRow(text: "caf\u{E9}", prompt: "cafe\u{301}"),
    PastePromptRow(text: " ", prompt: "  "),
    PastePromptRow(text: "[Image #1]", prompt: "[Image #1]"),
    PastePromptRow(text: "ok [Image #1]", prompt: "ok [Image #1]"),
    PastePromptRow(text: "ok [Image #1]", prompt: wrapped("ok [Image #1]")),
    PastePromptRow(text: " ", prompt: wrapped(" ")),
    PastePromptRow(text: "review this", prompt: "    review this"),
    PastePromptRow(text: "review this", prompt: "\nreview this"),
  ]

private let hooksWithoutAPrompt: [Named<(PastePromptRow, JSON?)>] = [
  Named("no prompt, an image-only paste", (PastePromptRow(text: "", images: 1, prompt: ""), nil)),
  Named("no prompt, a blank paste", (PastePromptRow(text: " ", prompt: ""), nil)),
  Named("a prompt that is no string, a blank paste", (PastePromptRow(text: " ", prompt: ""), .number(5))),
]

/// The answer to a permission card, whether sbd saw the turn start, and whether the windows start again.
private let cardAnswers: [Named<(JSON, Bool, Bool)>] = [
  Named("an interrupt, start missed", (["interrupted": true], false, true)),
  Named("a denial, start missed", (["behavior": "deny"], false, true)),
  Named("an interrupt, turn ran", (["interrupted": true], true, true)),
  Named("a denial, turn ran", (["behavior": "deny"], true, true)),
  Named("a denial with a message", (["behavior": "deny", "message": "not now"], false, false)),
  Named("a denial that continues", (["behavior": "deny", "continues": true], false, false)),
  Named("an allow", (["behavior": "allow"], false, false)),
  Named("a denial of a card that is not open", (["behavior": "deny", "card": 987_654], false, false)),
]

/// The newest turn end of a read, the one of the read before it, whether codex runs, and whether the windows start
/// again.
private let rolloutReads: [Named<(UInt64?, UInt64?, Bool, Bool)>] = [
  Named("a later turn end", (900, 800, true, true)),
  Named("the turn end of the read before", (800, 800, true, false)),
  Named("no turn end", (nil, nil, true, false)),
  Named("a later turn end after codex exited", (900, 800, false, false)),
]

/// sbd counts a pasted message as on its way until claude confirms it with a UserPromptSubmit, or until 10 s pass
/// after the later of the paste's return and the end of a turn. No automatic removal stops the session meanwhile
/// (#1157).
@Suite struct UnconfirmedPasteTests {
  // MARK: The window

  @Test func aPasteThatLandsAfterAnotherTurnEndedWaits() throws {
    let b = try PasteBench()
    b.close("hold-paste")
    b.queuePaste("keep this session")
    try b.takeTurn("<task-notification>done</task-notification>", "p2")

    try b.open("hold-paste")
    try b.finishPastes()

    b.expectAMessageWaits()
  }

  @Test func theWindowStartsAgainWhenThePasteReturns() throws {
    let b = try PasteBench()
    try b.pasteWithoutReturning("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.endWindows()

    try b.open("hold-delivered")
    try b.finishPastes()

    b.expectAMessageWaits()
  }

  /// claude keeps the message in its own queue until the turn ends.
  @Test(arguments: turnEnds)
  func theWindowStartsAgainWhenATurnEnds(_ end: Named<SelfRemovalStep>) throws {
    let b = try PasteBench()
    try b.send(.prompt("a long task", "p2"))
    try b.paste("keep this session")
    try b.send(.prompt("another prompt", "p2"))
    b.endWindows()
    try #require(!b.dropsMessage)

    try b.send(end.value)

    b.expectAMessageWaits()
  }

  /// sbd can miss the UserPromptSubmit of a turn that makes no tool call, so it sees no turn run.
  @Test(arguments: [
    Named("Stop", SelfRemovalStep.stop("p3")),
    Named("StopFailure", .hook("StopFailure", ["prompt_id": "p3", "error": "server_error"])),
    Named("Interrupt", .hook("Interrupt", [:])),
    Named("the SessionEnd of /clear", .hook("SessionEnd", ["reason": "clear"])),
    Named("the SessionEnd of /resume", .hook("SessionEnd", ["reason": "resume"])),
  ])
  func theWindowStartsAgainWhenATurnEndsWhoseStartSbdMissed(_ end: Named<SelfRemovalStep>) throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.endWindows()
    try #require(!b.dropsMessage)

    try b.send(end.value)

    b.expectAMessageWaits()
  }

  @Test(arguments: [
    Named("a subagent's Stop", SelfRemovalStep.hook("Stop", ["prompt_id": "p2", "agent_id": "agent-1"])),
    Named("the idle prompt", .hook("Notification", ["notification_type": "idle_prompt"])),
    Named("claude's exit hook", .hook("SessionEnd", ["reason": "other"])),
    Named("claude's exit hook without a reason", .hook("SessionEnd", [:])),
    Named("sbd's stop", .event("stopped", ["reason": "removal"])),
    Named("the tick's exit check", .event("exited", [:])),
  ])
  func anEventAfterWhichClaudeSubmitsNothingStartsNoWindow(_ event: Named<SelfRemovalStep>) throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.endWindows()

    try b.send(event.value)

    b.expectNoMessageWaits()
  }

  /// An answer that interrupts the turn, or that denies the call with no message, ends the turn with no hook after it.
  @Test(arguments: cardAnswers)
  func theWindowStartsAgainOnlyWhenACardsAnswerEndsTheTurn(_ row: Named<(JSON, Bool, Bool)>) throws {
    let (answer, turnRan, restarts) = row.value
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.send(.prompt("another prompt", "p2"))
    if !turnRan { try b.send(.stop("p2")) }
    let card = try b.openPermissionCard()
    try #require(b.turnRunning == turnRan)
    b.endWindows()

    try b.send(.event("answered", .object(["card": .number(Double(card))].merging(answer.object ?? [:]) { $1 })))

    #expect(b.dropsMessage == restarts)
    #expect(!b.turnRunning)
  }

  @Test(arguments: ["SessionEnd", "stopped", "exited"])
  func theExitOfAClaudeWhoseTurnRanStartsNoWindow(_ exit: String) throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.send(.prompt("another prompt", "p2"))
    b.endWindows()

    try b.send(.event(exit, [:]))

    b.expectNoMessageWaits()
  }

  @Test func aMessageThatClaudeNeverConfirmsStopsWaitingWhenItsWindowEnds() throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.expectAMessageWaits()

    b.endWindows()

    b.expectNoMessageWaits()
  }

  @Test func aNewPasteToAnIdleSessionDropsTheOnesWhoseWindowEnded() throws {
    let b = try PasteBench()
    try b.paste("first")
    try b.takeTurn("another prompt", "p2")
    b.endWindows()

    try b.paste("second")

    #expect(b.unconfirmed == ["second"])
  }

  // MARK: Pastes that no prompt can confirm

  @Test func aLaunchForgetsThePastesOfTheLastClaude() throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.expectAMessageWaits("before the launch")

    b.service.queue.sync { b.service.noteLaunch(id, prompt: nil, sent: nil) }

    b.expectNoMessageWaits("after the launch")
  }

  /// The rollout of a Codex without hooks can show the end of the turn that ran before the paste.
  @Test func aCodexTurnEndBeforeThePasteReturnsLeavesTheMessageWaiting() throws {
    let b = try PasteBench()
    try b.pasteWithoutReturning("keep this session")
    b.noteRolloutTurnEnd()
    b.endWindows()

    try b.open("hold-delivered")
    try b.finishPastes()

    b.expectAMessageWaits()
  }

  /// Codex submits the message that it held when a turn ends. The first turn end records `rollout-turn-ended`, and
  /// each later one is a turn that ran with the paste behind it.
  @Test(arguments: rolloutReads)
  func onlyANewTurnEndOfARunningCodexStartsTheWindowAgain(_ row: Named<(UInt64?, UInt64?, Bool, Bool)>) throws {
    let (end, earlier, running, restarts) = row.value
    let b = try PasteBench()
    try b.paste("keep this session")
    b.noteRolloutTurnEnd()
    b.endWindows()

    b.noteRolloutTurnEnd(at: end, earlier: earlier, running: running)

    #expect(b.dropsMessage == restarts)
  }

  /// The read after codex exited can reach the end of the paste's turn first.
  @Test func theFirstTurnEndOfACodexThatExitedStartsNoWindow() throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    b.endWindows()

    b.noteRolloutTurnEnd(at: .max, earlier: nil, running: false)

    #expect(b.service.queue.sync { b.service.entries[id]?.inFlight == nil })
    b.expectNoMessageWaits()
  }

  @Test(arguments: [false, true])
  func aCodexTurnEndAfterThePasteReturnedLeavesTheMessageWaiting(windowEnded: Bool) throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    if windowEnded { b.endWindows() }

    b.noteRolloutTurnEnd()

    b.expectAMessageWaits()
  }

  /// The message goes back to the queue, and its retry adds a record of its own.
  @Test func aPasteThatTmuxFailsLeavesNoRecord() throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let tmux = "\(folder)/tmux"
    try "#!/bin/sh\ncase \" $* \" in *\" load-buffer \"*) exit 1 ;; esac\n".write(
      toFile: tmux, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmux)
    let b = try PasteBench(config: ["tmux": .string(tmux)])

    b.queuePaste("keep this session")

    #expect(
      waitUntil(seconds: 30) {
        b.service.queue.sync {
          (try? b.service.store.events(session: id, kinds: ["requeued"]))?.isEmpty == false
            && b.service.entries[id]?.unconfirmedPastes.isEmpty == true
        }
      })
  }

  // MARK: Confirmation

  @Test func theMessagesOwnPromptConfirmsIt() throws {
    let b = try PasteBench()
    try b.paste("keep this session")

    try b.takeTurn("keep this session", "p2")

    b.expectNoMessageWaits()
  }

  @Test func thePasteStaysConfirmedWhenItReturnsAfterItsOwnPrompt() throws {
    let b = try PasteBench()
    try b.pasteWithoutReturning("keep this session")
    try b.takeTurn("keep this session", "p2")

    try b.open("hold-delivered")
    try b.finishPastes()

    b.expectNoMessageWaits()
  }

  @Test(arguments: promptsOfThePaste)
  func aPromptThatIsThePastedMessageConfirmsIt(_ row: PastePromptRow) throws {
    let b = try PasteBench()
    try b.paste(row.text, images: row.images)

    try b.takeTurn(row.prompt, "p2")

    b.expectNoMessageWaits()
  }

  @Test(arguments: promptsThatOnlyContainTheMessage)
  func aPromptThatOnlyContainsTheMessageDoesNotConfirmIt(_ row: PastePromptRow) throws {
    let b = try PasteBench()
    try b.paste(row.text, images: row.images)

    try b.takeTurn(row.prompt, "p2")

    b.expectAMessageWaits()
  }

  @Test func thePromptOfAnImageDoesNotConfirmALaterMessageThatReadsTheSame() throws {
    let b = try PasteBench()
    try b.paste("", images: 1)
    try b.paste("[Image #1]")

    try b.takeTurn("[Image #1]", "p2")

    #expect(b.unconfirmed == ["", "[Image #1]"])
    b.expectAMessageWaits()
  }

  /// The payload shows no text that claude submitted. An image-only paste and a blank one both type no text.
  @Test(arguments: hooksWithoutAPrompt)
  func aHookWithoutAPromptConfirmsNoPaste(_ row: Named<(PastePromptRow, JSON?)>) throws {
    let b = try PasteBench()
    try b.paste(row.value.0.text, images: row.value.0.images)

    var payload: [String: JSON] = ["prompt_id": "p2"]
    payload["prompt"] = row.value.1
    try b.send(.hook("UserPromptSubmit", payload))
    try b.send(.stop("p2"))

    b.expectAMessageWaits()
  }

  @Test func aPromptWithThePlanCommandConfirmsAMessageThatHasIt() throws {
    let b = try PasteBench()
    try b.paste("/plan ok")

    try b.takeTurn("/plan ok", "p2")

    b.expectNoMessageWaits()
  }

  @Test func aSubagentsPromptDoesNotConfirmTheMessage() throws {
    let b = try PasteBench()
    try b.paste("ok")

    try b.send(.hook("UserPromptSubmit", ["prompt": "ok", "prompt_id": "p2", "agent_id": "agent-1"]))

    b.expectAMessageWaits()
  }

  @Test func onePromptConfirmsOnlyOneOfTwoIdenticalMessages() throws {
    let b = try PasteBench()
    try b.paste("ok")
    try b.paste("ok")

    try b.takeTurn("ok", "p2")
    b.expectAMessageWaits("after the first prompt")

    try b.takeTurn("ok", "p3")
    b.expectNoMessageWaits("after the second prompt")
  }

  @Test func thePromptOfTheFirstMessageLeavesTheSecondWaiting() throws {
    let b = try PasteBench()
    try b.paste("first")
    try b.paste("second")

    try b.takeTurn("first", "p2")

    b.expectAMessageWaits()
  }

  /// claude takes messages in order, so sbd missed the prompt of the first one.
  @Test func thePromptOfTheSecondMessageConfirmsTheFirstToo() throws {
    let b = try PasteBench()
    try b.paste("first")
    try b.paste("second")

    try b.takeTurn("second", "p2")

    b.expectNoMessageWaits()
  }

  // MARK: Built-in commands

  /// Claude Code runs a built-in command without a UserPromptSubmit.
  @Test(arguments: ["/compact", "/compact keep the plan", "/clear"])
  func aBuiltInCommandDoesNotWaitOnceItsPasteReturned(_ command: String) throws {
    let b = try PasteBench()

    try b.paste(command)
    b.expectNoMessageWaits("after the paste")

    try b.takeTurn("another prompt", "p2")
    b.expectNoMessageWaits("after the next turn")
  }

  // MARK: A session's removal of itself

  @Test func theJobMayNotStopTheSessionWhileAMessageIsOnItsWay() throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    let prompts = b.service.queue.sync { b.service.beginRemovalRequest(id) }

    #expect(!b.mayStop(prompts: prompts))

    b.endWindows()
    #expect(b.mayStop(prompts: prompts))
  }

  /// The session can ask within the window of the message that told it to.
  @Test func aRequestRightAfterAPasteIsStoredAndStartsOnceTheWindowEnds() throws {
    let b = try PasteBench()
    try b.paste("Remove yourself.")
    try b.send(.prompt("Remove yourself, please.", "p2"))
    let prompts = b.service.queue.sync { b.service.beginRemovalRequest(id) }
    try #require(b.dropsMessage)

    #expect(throws: Never.self) { try b.storeSelfRemoval(prompts: prompts) }
    try b.send(.stop("p2"))
    b.applyAtTurnEnd()
    #expect(b.h.removal() == nil)
    #expect(b.h.session()?.atTurnEnd?.value.removal != nil)

    b.endWindows()
    b.applyAtTurnEnd()
    #expect(b.h.removal()?.selfRequest != nil)
  }

  @Test func aRequestInTheTurnOfItsOwnMessageStartsWhenTheTurnEnds() throws {
    let b = try PasteBench()
    try b.paste("Remove yourself.")
    try b.send(.prompt("Remove yourself.", "p2"))
    let prompts = b.service.queue.sync { b.service.beginRemovalRequest(id) }

    try b.storeSelfRemoval(prompts: prompts)
    try b.send(.stop("p2"))
    b.applyAtTurnEnd()

    #expect(b.h.removal()?.selfRequest != nil)
  }
}
