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
    service.queue.sync { service.notePromptTaken(id, CodexRollout.TurnEnd(start: .max, t: nil)) }
    #expect(service.queue.sync { service.entries[id]?.inFlight == nil })
  }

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

  /// claude shows an attached image as `[Image #1]` and not as the path that sbd pasted.
  @Test func aPromptWithAnImageConfirmsAMessageWithAnAttachment() throws {
    let b = try PasteBench()
    try b.paste("Look at this\n\(b.h.home.attachmentsFolder(id))/shot.png")

    try b.takeTurn("Look at this\n[Image #1]", "p2")

    b.expectNoMessageWaits()
  }

  @Test(arguments: [
    "look at the tokens", "ok, and rebase too", "say ok", "is this ok?", "OK",
    "<task-notification>ok</task-notification>", "/plan ok",
  ])
  func aPromptThatOnlyContainsTheMessageDoesNotConfirmIt(_ prompt: String) throws {
    let b = try PasteBench()
    try b.paste("ok")

    try b.takeTurn(prompt, "p2")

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
