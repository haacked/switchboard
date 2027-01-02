import Foundation
import Testing

@testable import SwitchboardCore

private let readTheReply = "read its last reply and decide what's next"
private let pauseLine = "Paused by you"
/// A time after every event of a test.
private let later: Int64 = 500_000

private let newPrompt = "a new prompt"
private let ciFailed = "CI failed"
private let prMerged = "the PR merged"

/// The events of a turn that ended with `reply`.
private func turn(_ reply: String, start: Int64 = 0) -> [Event] {
  [
    event("UserPromptSubmit", start, ["prompt": "go"]),
    event("Stop", start + 1, ["last_assistant_message": .string(reply)]),
  ]
}

private func failedDepotRun(on head: String = samplePRHead) -> DepotRun {
  DepotRun(id: "run1", headSha: head, status: "failed", jobs: 3, failed: [DepotRun.Job(name: "tests")])
}

/// The PermissionRequest of `touch x`, as event `id`, so its card's id is `id`.
private func touchRequest(_ id: Int64, _ t: Int64) -> Event {
  Event(id: id, session: "s1", t: t, kind: "PermissionRequest", data: .object(touch))
}

private func ackEvent(_ t: Int64, reason: String = readTheReply, head: String? = nil) -> Event {
  var data: [String: JSON] = ["state": "needs_you", "reason": .string(reason)]
  if let head { data["head"] = .string(head) }
  return event("ack", t, data)
}

/// Expects a watch that no event woke. A missing watch fails too, so a fold that drops the watch can't pass a no-wake
/// test.
private func expectNoWake(_ f: SessionFacts, sourceLocation: SourceLocation = #_sourceLocation) {
  #expect(f.pauseWatch != nil, "the pause watch is gone", sourceLocation: sourceLocation)
  #expect(f.pauseWatch?.woke == nil, sourceLocation: sourceLocation)
}

/// A new prompt, a failed CI run, or the PR's merge wakes a paused session, which stays paused. The suites nest under
/// one name, so `--filter 'SwitchboardCoreTests\.PauseWakeTests'` runs them all.
@Suite struct PauseWakeTests {}

// MARK: The watch

extension PauseWakeTests {
  @Suite struct Watch {
    @Test func aPausedEventStartsTheWatch() {
      let f = facts(turn("Done.") + [pausedEvent(2)])

      expectNoWake(f)
    }

    @Test func aSessionThatWasNeverPausedHasNoWatch() {
      #expect(facts(turn("Done.") + [touchRequest(9, 3)]).pauseWatch == nil)
    }

    @Test func anUnpausedEventEndsTheWatch() {
      #expect(facts(turn("Done.") + [pausedEvent(2), unpausedEvent(3)]).pauseWatch == nil)
    }

    @Test func aResumeEndsAWokenWatch() {
      #expect(facts(turn("Done.") + [pausedEvent(2), touchRequest(9, 3), unpausedEvent(4)]).pauseWatch == nil)
    }

    @Test func aSecondPauseClearsTheWake() {
      let events = turn("Done.") + [pausedEvent(2), touchRequest(9, 3)]
      #expect(facts(events).pauseWatch?.woke == newPrompt)

      expectNoWake(facts(events + [pausedEvent(4)]))
    }

    @Test func aTriggerAfterASecondPauseWakesItAgain() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          pausedEvent(3), touchRequest(9, 4), pausedEvent(5), try prEvent(6, readyPR(checks: "FAILURE")),
        ])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    @Test func aPauseAfterAResumeStartsANewWatch() {
      let f = facts(turn("Done.") + [pausedEvent(2), touchRequest(9, 3), unpausedEvent(4), pausedEvent(5)])

      expectNoWake(f)
    }

    @Test(arguments: [pausedEvent(50), unpausedEvent(50)])
    func pausingAndResumingLeaveTheLastActivity(_ e: Event) {
      #expect(facts(turn("Done.") + [e]).lastActivity == facts(turn("Done.")).lastActivity)
    }

    /// sbd's snapshots encode the facts, so the watch must survive the snapshot.
    @Test func factsWithAWatchRoundTripThroughJSON() throws {
      let f = facts(turn("Done.") + [pausedEvent(2)])

      let decoded = try JSONCoding.convert(JSON(encoding: f), to: SessionFacts.self)

      #expect(decoded == f)
      expectNoWake(decoded)
    }

    @Test func factsWithAWokenWatchRoundTripThroughJSON() throws {
      let f = facts(turn("Done.") + [pausedEvent(2), touchRequest(9, 3)])

      let decoded = try JSONCoding.convert(JSON(encoding: f), to: SessionFacts.self)

      #expect(decoded == f)
      #expect(decoded.pauseWatch?.woke == newPrompt)
    }
  }
}

// MARK: Early wake

/// Every wake shape and every shape that must not wake, folded through `SessionFacts.apply`.
extension PauseWakeTests {
  @Suite struct EarlyWake {
    // A new prompt

    @Test func permissionPromptThatOpensWhilePausedWakesIt() {
      let f = facts(
        turn("Done.") + [
          pausedEvent(2), event("UserPromptSubmit", 3, ["prompt": "touch x"]), event("PreToolUse", 4, touchCall),
          touchRequest(5, 5),
        ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    @Test func questionThatOpensWhilePausedWakesIt() {
      let f = facts(
        turn("Done.") + [
          pausedEvent(2), event("UserPromptSubmit", 3, ["prompt": "pick"]), event("PreToolUse", 4, ask()),
        ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    @Test func questionRequestThatOpensWhilePausedWakesIt() {
      let f = facts(
        turn("Done.") + [
          pausedEvent(2), Event(id: 9, session: "s1", t: 3, kind: "PermissionRequest", data: .object(ask(id: nil))),
        ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    /// A send card opens no permission prompt or question.
    @Test func cardThatOpensWhilePausedWakesIt() throws {
      let f = facts(turn("Done.") + [pausedEvent(2), sendPending()])

      try #require(!f.cards.isEmpty)
      #expect(f.pauseWatch?.woke == newPrompt)
    }

    /// A prompt that only a Notification reported has no card and no PermissionRequest.
    @Test func notificationPromptThatOpensWhilePausedWakesIt() {
      let f = facts(
        turn("Done.") + [
          pausedEvent(2), event("UserPromptSubmit", 3, ["prompt": "go"]),
          event("PreToolUse", 4, tool("Bash", ["command": "ls"], id: "b1")),
          event(
            "Notification", 5, ["notification_type": "permission_prompt", "message": "Claude needs your permission"]),
        ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    @Test func promptThatWasOpenAtPauseTimeDoesNotWakeIt() {
      let f = facts(
        promptTurn(touchCall, touch) + [
          pausedEvent(3), event("PreToolUse", 4, tool("Read", ["file_path": "/a"], id: "r1")),
          event("Notification", 5, ["notification_type": "sb_test"]),
        ])

      expectNoWake(f)
    }

    @Test func questionThatWasOpenAtPauseTimeDoesNotWakeIt() {
      let f = facts(
        [event("UserPromptSubmit", 0, ["prompt": "pick"]), event("PreToolUse", 1, ask())] + [
          pausedEvent(2), event("PreToolUse", 3, tool("Read", ["file_path": "/a"], id: "r1")),
        ])

      expectNoWake(f)
    }

    @Test func sameToolAskingAgainAfterItsPromptClosedWakesIt() {
      let f = facts(
        promptTurn(touchCall, touch) + [
          pausedEvent(3), event("PostToolUse", 4, touchCall),
          event("PreToolUse", 5, tool("Bash", ["command": "touch x"], id: "b2")), touchRequest(7, 6),
        ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    @Test func sameQuestionAskedAgainWakesIt() {
      let f = facts(
        [event("UserPromptSubmit", 0, ["prompt": "pick"]), event("PreToolUse", 1, ask())] + [
          pausedEvent(2), event("PostToolUse", 3, ask()), event("PreToolUse", 4, ask(id: "q2")),
        ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    @Test func subagentPermissionRequestDoesNotWakeIt() {
      var request = touch
      request["agent_id"] = "a1"

      let f = facts(
        [event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(1)] + [
          Event(id: 9, session: "s1", t: 3, kind: "PermissionRequest", data: .object(request))
        ])

      expectNoWake(f)
    }

    // A failed CI run

    @Test(arguments: ["PENDING", "SUCCESS"])
    func checksThatFailAfterPendingOrPassingWakeIt(_ before: String) throws {
      let f = try prFacts(
        readyPR(checks: before), then: [pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE"))])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    @Test func checksThatErrorWakeIt() throws {
      let f = try prFacts(readyPR(), then: [pausedEvent(3), try prEvent(4, readyPR(checks: "ERROR"))])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    @Test func aFailedApprovalCheckDoesNotWakeIt() throws {
      let f = try prFacts(readyPR(), then: [pausedEvent(3), try prEvent(4, withApprovalGap(readyPR()))])

      expectNoWake(f)
    }

    @Test(arguments: [(PRState.closed, nil), (.merged, prMerged)] as [(PRState, String?)])
    func thePRsEndWithAFailedApprovalCheckIsNoCIFailure(_ state: PRState, _ reason: String?) throws {
      let open = withApprovalGap(readyPR())
      var ended = open
      ended.state = state

      let f = try prFacts(open, then: [pausedEvent(3), try prEvent(4, ended)])

      try #require(f.pauseWatch != nil)
      #expect(f.pauseWatch?.woke == reason)
    }

    @Test func anotherFailureAfterTheApprovalChecksWakesIt() throws {
      let failing = withoutApprovalGap(withApprovalGap(readyPR(), checks: [signOff, "Lint"]))

      let f = try prFacts(
        readyPR(),
        then: [pausedEvent(3), try prEvent(4, withApprovalGap(readyPR())), try prEvent(5, failing)])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    @Test func depotFailureOnTheHeadWithoutARollupFailureWakesIt() throws {
      var failing = readyPR(checks: "PENDING")
      failing.depot = failedDepotRun()

      let f = try prFacts(readyPR(checks: "PENDING"), then: [pausedEvent(3), try prEvent(4, failing)])

      try #require(f.pr?.checksFailed == false)
      #expect(f.pauseWatch?.woke == ciFailed)
    }

    @Test func depotFailureOnAnOlderHeadDoesNotWakeIt() throws {
      var pr = readyPR(checks: "PENDING")
      pr.depot = failedDepotRun(on: "older")

      let f = try prFacts(readyPR(checks: "PENDING"), then: [pausedEvent(3), try prEvent(4, pr)])

      expectNoWake(f)
    }

    @Test func checksThatWereFailingAtPauseTimeDoNotWakeItWhenReadAgain() throws {
      var retitled = readyPR(checks: "FAILURE")
      retitled.title = "a new title"

      let f = try prFacts(
        readyPR(checks: "FAILURE"),
        then: [pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE")), try prEvent(5, retitled)])

      expectNoWake(f)
    }

    @Test func checksThatFailAgainAfterPassingWakeIt() throws {
      let f = try prFacts(
        readyPR(checks: "FAILURE"),
        then: [
          pausedEvent(3), try prEvent(4, readyPR(checks: "SUCCESS")),
          try prEvent(5, readyPR(checks: "FAILURE")),
        ])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    @Test func pushWhoseNewHeadFailsAfterRunningWakesIt() throws {
      let f = try prFacts(
        readyPR(checks: "FAILURE"),
        then: [
          pausedEvent(3), try prEvent(4, readyPR(headSha: "pushed", checks: "PENDING")),
          try prEvent(5, readyPR(headSha: "pushed", checks: "FAILURE")),
        ])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    @Test func pushWhoseNewHeadFailsAfterPassingWakesIt() throws {
      let f = try prFacts(
        readyPR(),
        then: [pausedEvent(3), try prEvent(4, readyPR(headSha: "pushed", checks: "FAILURE"))])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    /// `ciFailed` never went from false to true, so the session does not wake.
    @Test func pushThatReadsFailingWithoutARunBetweenDoesNotWakeIt() throws {
      let f = try prFacts(
        readyPR(checks: "FAILURE"),
        then: [pausedEvent(3), try prEvent(4, readyPR(headSha: "pushed", checks: "FAILURE"))])

      expectNoWake(f)
    }

    @Test func checksThatPassDoNotWakeIt() throws {
      let f = try prFacts(
        readyPR(checks: "PENDING"), then: [pausedEvent(3), try prEvent(4, readyPR(checks: "SUCCESS"))])

      expectNoWake(f)
    }

    // The PR merging

    @Test func prThatMergesWakesIt() throws {
      let f = try prFacts(readyPR(), then: [pausedEvent(3), try prEvent(4, samplePR(state: .merged))])

      #expect(f.pauseWatch?.woke == prMerged)
    }

    @Test func prThatWasMergedAtPauseTimeDoesNotWakeItWhenReadAgain() throws {
      var retitled = samplePR(state: .merged)
      retitled.title = "a new title"

      let f = try prFacts(
        samplePR(state: .merged),
        then: [pausedEvent(3), try prEvent(4, samplePR(state: .merged)), try prEvent(5, retitled)])

      expectNoWake(f)
    }

    @Test func prThatClosesWithoutAMergeDoesNotWakeIt() throws {
      let f = try prFacts(readyPR(), then: [pausedEvent(3), try prEvent(4, samplePR(state: .closed))])

      expectNoWake(f)
    }

    @Test func firstPREventAfterThePauseThatShowsAMergedPRWakesIt() throws {
      let f = facts(turn("Done.") + [pausedEvent(2), try prEvent(3, samplePR(state: .merged))])

      #expect(f.pauseWatch?.woke == prMerged)
    }

    @Test func prEventThatDropsThePRDoesNotWakeIt() throws {
      let f = try prFacts(readyPR(), then: [pausedEvent(3), try prEvent(4, nil)])

      expectNoWake(f)
    }

    /// The order of the rules names the wake when two hold on one event.
    @Test func eventThatFailsTheChecksAndMergesNamesTheFailure() throws {
      let f = try prFacts(
        readyPR(), then: [pausedEvent(3), try prEvent(4, samplePR(state: .merged, checks: "FAILURE"))])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    // Not a break

    @Test func replyThatAsksAQuestionInItsTextDoesNotWakeIt() {
      let f = facts(turn("Done.") + [pausedEvent(2)] + turn("Which database, Postgres or SQLite?", start: 3))

      expectNoWake(f)
    }

    @Test func newTurnDoesNotWakeIt() {
      let f = facts(turn("Done.") + [pausedEvent(2), event("UserPromptSubmit", 3, ["prompt": "more"])])

      expectNoWake(f)
    }

    @Test func waitThatResolvesWithNotifyDoesNotWakeIt() throws {
      let wait = waitOn(.manual, note: "ask Alex", then: .notify)
      let f = facts(turn("Done.") + [pausedEvent(2), try resolved(wait, "time to recheck", 3)])

      expectNoWake(f)
    }

    @Test func conflictDoesNotWakeIt() throws {
      let f = try prFacts(
        readyPR(), then: [pausedEvent(3), try prEvent(4, readyPR(mergeable: .conflicting))])

      expectNoWake(f)
    }

    @Test func requestedChangesDoNotWakeIt() throws {
      var reviewed = readyPR()
      reviewed.reviewDecision = .changesRequested
      reviewed.verdicts = [sampleVerdict("alice", "CHANGES_REQUESTED")]

      let f = try prFacts(readyPR(), then: [pausedEvent(3), try prEvent(4, reviewed)])

      expectNoWake(f)
    }

    @Test func reviewCommentDoesNotWakeIt() throws {
      let comment = PRComment(id: "IC_1", author: "alice", createdAt: "2026-10-25T00:00:00Z", body: "Looks off.")

      let f = try prFacts(
        readyPR(), then: [pausedEvent(3), try prEvent(4, readyPR(), comments: [comment])])

      expectNoWake(f)
    }

    @Test func prThatBecomesReadyToMergeDoesNotWakeIt() throws {
      let f = try prFacts(
        readyPR(mergeable: .conflicting), then: [pausedEvent(3), try prEvent(4, readyPR())])

      expectNoWake(f)
    }

    @Test func doneEventDoesNotWakeIt() {
      let f = facts(turn("Done.") + [pausedEvent(2), event("done", 3)])

      expectNoWake(f)
    }

    @Test func promptAfterTheResumeLeavesNoWatch() {
      let f = facts(turn("Done.") + [pausedEvent(2), unpausedEvent(3), touchRequest(9, 4)])

      #expect(f.pauseWatch == nil)
    }

    @Test func ciFailureAfterTheResumeLeavesNoWatch() throws {
      let f = try prFacts(
        readyPR(), then: [pausedEvent(3), unpausedEvent(4), try prEvent(5, readyPR(checks: "FAILURE"))])

      #expect(f.pauseWatch == nil)
    }

    @Test func secondWakeKeepsTheFirstReason() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE")), try prEvent(5, samplePR(state: .merged)),
        ])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    @Test func promptAfterACIWakeKeepsTheCIReason() throws {
      let f = try prFacts(
        readyPR(), then: [pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE")), touchRequest(9, 5)])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    // Replay

    /// Each cut is an sbd restart: a snapshot of the events before it, and the log's later events applied on top.
    @Test func everySnapshotCutGivesTheSameWatchAsReplayingTheEventLog() throws {
      let events = [
        event("UserPromptSubmit", 0, ["prompt": "go"]), event("Stop", 1, ["last_assistant_message": "Pushed."]),
        try prEvent(2, readyPR()), pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE")),
        ackEvent(5), try prEvent(6, readyPR()), try prEvent(7, readyPR(checks: "FAILURE")),
      ]

      try forEachSnapshotCut(of: pausedSession(), events) { cut, second, full in
        #expect(full.facts.pauseWatch?.woke == ciFailed, "cut \(cut)")
        #expect(second.snapshot.replay.facts.pauseWatch == full.facts.pauseWatch, "cut \(cut)")
      }
    }

    /// sbd restores a snapshot and then applies the events after it.
    @Test func snapshotThenTheRemainingEventsGivesTheSameWatchAsAFullReplay() throws {
      let head = turn("Done.") + [pausedEvent(2)]
      let tail = [
        event("UserPromptSubmit", 3, ["prompt": "touch x"]), event("PreToolUse", 4, touchCall), touchRequest(5, 5),
      ]
      var restored = try JSONCoding.convert(JSON(encoding: facts(head)), to: SessionFacts.self)

      for e in tail { restored.apply(e) }

      #expect(restored.pauseWatch == facts(head + tail).pauseWatch)
      #expect(restored.pauseWatch?.woke == newPrompt)
    }
  }
}

// MARK: Shapes that only a pause has

extension PauseWakeTests {
  @Suite struct PausingSession {
    /// The call ran when the user paused the session, and its prompt opened before claude reached a stopping point.
    @Test func aPromptOfACallThatStartedBeforeThePauseWakesIt() {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, touchCall), pausedEvent(2),
        touchRequest(3, 3),
      ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    @Test func aCardThatOpensDuringTheRunningCallWakesIt() {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]),
        event("PreToolUse", 1, tool("Bash", ["command": "sb send"], id: "b1")), pausedEvent(2), sendPending(),
      ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    /// sbd denies each new tool call of a pausing session and records `pause-denied`.
    @Test func aDeniedToolCallDoesNotWakeIt() {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(1), event("PreToolUse", 2, touchCall),
        event("pause-denied", 3, ["tool_use_id": "b1"]),
      ])

      expectNoWake(f)
    }

    /// sbd folds the PreToolUse before it denies the call, and the user never sees the question.
    @Test func aDeniedQuestionDoesNotWakeIt() {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(1), event("PreToolUse", 2, ask()),
        event("pause-denied", 3, ["tool_use_id": "q1"]),
      ])

      expectNoWake(f)
    }

    /// A denied call without an id pairs with its own deny, and the denied question is not open any more.
    @Test func aDeniedQuestionWithoutAnIdDoesNotWakeIt() {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(1), event("PreToolUse", 2, ask(id: nil)),
        event("pause-denied", 3, ["tool_use_id": .null]),
      ])

      expectNoWake(f)
      #expect(f.openQuestion == nil)
    }

    /// sbd can stop between the two events, and a snapshot then holds the state between them.
    @Test func aSnapshotBetweenAQuestionAndItsDenyKeepsNoWake() throws {
      for id in ["q1", nil] {
        let asked = facts([
          event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(1), event("PreToolUse", 2, ask(id: id)),
        ])
        var restored = try JSONCoding.convert(JSON(encoding: asked), to: SessionFacts.self)

        restored.apply(event("pause-denied", 3, ["tool_use_id": id.map(JSON.string) ?? .null]))

        expectNoWake(restored)
      }
    }

    @Test(arguments: [newPrompt, ciFailed])
    func aDeniedQuestionKeepsAnEarlierWake(_ why: String) throws {
      let trigger =
        why == ciFailed ? try prEvent(5, readyPR(checks: "FAILURE")) : touchRequest(9, 5)
      let f = try prFacts(
        readyPR(),
        then: [
          event("UserPromptSubmit", 3, ["prompt": "go"]), pausedEvent(4), trigger, event("PreToolUse", 6, ask()),
          event("pause-denied", 7, ["tool_use_id": "q1"]),
        ])

      #expect(f.pauseWatch?.woke == why)
    }

    @Test func theDenyOfAnotherCallKeepsAQuestionsWake() {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(1), event("PreToolUse", 2, ask()),
        event("pause-denied", 3, ["tool_use_id": "b1"]),
      ])

      #expect(f.pauseWatch?.woke == newPrompt)
      #expect(f.openQuestion != nil)
    }

    /// `stop()` defers the open question, so its card stays while claude exits.
    @Test func theStopOfASessionPausedWithAnOpenQuestionDoesNotWakeIt() {
      let f = facts(
        questionTurn() + [pausedEvent(4), event("deferred", 5, ["card": 3]), event("stopped", 6, ["reason": "paused"])])

      #expect(!f.cards.isEmpty)
      expectNoWake(f)
    }

    @Test func aCIFailureAfterClaudeStoppedWakesIt() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          pausedEvent(3), event("stopped", 4, ["reason": "paused"]), try prEvent(5, readyPR(checks: "FAILURE")),
        ])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    /// No event marks the end of a request's hold, so only the time moves.
    @Test func aRequestHoldThatEndsDoesNotBringItBack() throws {
      let request = event(
        "request", 10,
        [
          "state": "needs_you", "reason": "merge main in; #42 conflicts with main", "message": "Merge main in.",
          "head": .string(samplePRHead), "until": 1_000, "readMs": 100,
        ])
      let f = try prFacts(readyPR(mergeable: .conflicting), then: [request, pausedEvent(20)])
      try #require(f.request != nil)
      try #require(Attention.unpaused(session(), f, now: 2_000).state == .needsYou)

      expectNoWake(f)
      #expect(pauseShown(pausedSession(), f, at: 2_000) == Verdict(state: .waiting, reason: pauseLine))
    }
  }
}

// MARK: Replies and waits stay hidden

extension PauseWakeTests {
  @Suite struct StaysHidden {
    func expectHidden(
      _ f: SessionFacts, _ s: Session = pausedSession(), at now: Int64 = later,
      sourceLocation: SourceLocation = #_sourceLocation
    ) {
      let summary = auditSummary(f, session: s, now: now)
      #expect(summary.state == .waiting, sourceLocation: sourceLocation)
      #expect(summary.reason == pauseLine, sourceLocation: sourceLocation)
      #expect(summary.inPausedGroup, sourceLocation: sourceLocation)
      #expect(Triage.order([summary]).isEmpty, sourceLocation: sourceLocation)
    }

    @Test(arguments: ["Done again.", "Which database, Postgres or SQLite?", "Want me to push?"])
    func aReplyDuringThePauseStaysHidden(_ reply: String) throws {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(1),
        event("Stop", 2, ["last_assistant_message": .string(reply)]),
      ])
      try #require(AttentionState.inbox.contains(Attention.unpaused(session(), f, now: later).state))

      expectHidden(f)
    }

    @Test func aWaitThatResolvesWithNotifyStaysHidden() throws {
      let wait = waitOn(.manual, note: "ask Alex", then: .notify)
      let f = facts(turn("Done.") + [pausedEvent(2), try resolved(wait, "time to recheck", 3)])
      try #require(AttentionState.inbox.contains(Attention.unpaused(session(), f, now: later).state))

      expectHidden(f)
    }

    /// No event marks a wait going overdue, so only the time moves.
    @Test func aWaitThatGoesOverdueDuringThePauseStaysHidden() throws {
      let recheck: Int64 = 2 * 3_600_000
      var wait = waitOn(.ci, pr: Wait.PullRequest(number: 1))
      wait.recheck = recheck
      let s = pausedSession(waits: [wait])
      let f = facts(turn("Done.") + [pausedEvent(2)])
      try #require(Attention.unpaused(s, f, now: recheck).state == .needsYou)

      expectHidden(f, s, at: recheck)
    }
  }
}

// MARK: The shown verdict

extension PauseWakeTests {
  @Suite struct WokenVerdict {
    @Test(arguments: PausableItem.allCases)
    func aWokenItemShowsItsUnpausedVerdict(_ item: PausableItem) throws {
      let s = item.session(pauseOf())
      let f = try item.wokenFacts()
      let unpaused = Attention.unpaused(s, f, now: later)
      try #require(AttentionState.inbox.contains(unpaused.state))

      let v = pauseShown(s, f, at: later)

      #expect(v == unpaused)
      #expect(v.pauseWake == ciFailed)
      #expect(v.pauseDue == nil)
    }

    @Test(arguments: PausableItem.allCases)
    func aWokenItemIsInTheInboxAndNotInThePausedGroup(_ item: PausableItem) throws {
      let s = auditSummary(try item.wokenFacts(), session: item.session(pauseOf()), now: later)

      #expect(!s.inPausedGroup)
      #expect(Triage.order([s]).map(\.id) == ["s1"])
    }

    /// The wake is a field of its own, so the item is the one that the session shows without the pause.
    @Test(arguments: PausableItem.allCases)
    func aWokenItemKeepsItsTitleAndRef(_ item: PausableItem) throws {
      let f = try item.wokenFacts()

      let without = try #require(auditSummary(f, session: item.session(nil), now: later).triage)
      let with = try #require(auditSummary(f, session: item.session(pauseOf()), now: later).triage)

      #expect(with.title == without.title)
      #expect(with.ref == without.ref)
    }

    @Test(arguments: [newPrompt, ciFailed, prMerged])
    func theVerdictNamesEachReason(_ why: String) throws {
      let trigger: Event =
        switch why {
        case newPrompt: touchRequest(9, 5)
        case ciFailed: try prEvent(5, readyPR(checks: "FAILURE"))
        default: try prEvent(5, samplePR(state: .merged))
        }
      let f = try prFacts(readyPR(), dirty: 1, then: [pausedEvent(4), trigger])

      #expect(pauseShown(pausedSession(), f, at: later).pauseWake == why)
    }

    /// An acknowledgment moves only Inbox verdicts. A woken pause shows every state.
    @Test(arguments: AttentionState.allCases)
    func theLayerShowsAWokenVerdictOfEveryState(_ state: AttentionState) {
      let f = facts(turn("Done.") + [pausedEvent(2), touchRequest(9, 3)])

      let v = Attention.pauseWoken(
        Verdict(state: .waiting, reason: pauseLine), base: Verdict(state: state, reason: "r"), f)

      #expect(v == Verdict(state: state, reason: "r"))
      #expect(v.pauseWake == newPrompt)
    }

    @Test func theLayerLeavesAVerdictWithoutABase() {
      let paused = Verdict(state: .waiting, reason: pauseLine)

      let v = Attention.pauseWoken(paused, base: nil, facts(turn("Done.") + [pausedEvent(2)]))

      #expect(v == paused)
      #expect(v.pauseWake == nil)
    }

    @Test func aWokenCleanMergeShowsDoneAndIsNotInThePausedGroup() throws {
      let f = try prFacts(
        readyPR(), dirty: 0, then: [pausedEvent(4), try prEvent(5, samplePR(state: .merged))])

      let s = auditSummary(f, session: pausedSession(), now: later)

      #expect(s.state == .done)
      #expect(s.pauseWake == prMerged)
      #expect(!s.inPausedGroup)
      #expect(s.pause != nil)
      #expect(!s.markedDone)
    }

    @Test func aMergeWithUncommittedFilesNeedsYou() throws {
      let f = try prFacts(
        readyPR(), dirty: 2, then: [pausedEvent(4), try prEvent(5, samplePR(state: .merged))])

      let s = auditSummary(f, session: pausedSession(), now: later)

      #expect(s.state == .needsYou)
      #expect(s.reason == "#42 merged; commit or discard the uncommitted changes")
      #expect(s.pauseWake == prMerged)
      #expect(Triage.order([s]).map(\.id) == ["s1"])
    }

    @Test func aSessionThatWakesDuringItsTurnShowsWorking() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          event("UserPromptSubmit", 3, ["prompt": "more"]), pausedEvent(4),
          try prEvent(5, readyPR(checks: "FAILURE")),
        ])

      let s = auditSummary(f, session: pausedSession(), now: later)

      #expect(s.state == .working)
      #expect(s.pauseWake == ciFailed)
      #expect(!s.inPausedGroup)
    }

    @Test func aWokenSessionWithAWaitShowsTheWait() {
      let s = pausedSession(waits: [waitOn(.manual, note: "the deploy of #42")])
      // The prompt opened and claude then exited, so the session's own wait decides its verdict.
      let f = facts(
        turn("Done.") + [
          pausedEvent(2), event("UserPromptSubmit", 3, ["prompt": "go"]),
          event("Notification", 4, ["notification_type": "permission_prompt", "message": "Allow Bash?"]),
          event("stopped", 5, ["reason": "paused"]),
        ])

      let summary = auditSummary(f, session: s, now: later)

      #expect(summary.state == .waiting)
      #expect(summary.reason == "the deploy of #42")
      #expect(summary.pauseWake == newPrompt)
      #expect(!summary.inPausedGroup)
    }

    /// No message starts a paused session's turn, so a queued one must not hide the woken item.
    @Test func aQueuedMessageDoesNotHideAWokenItem() throws {
      let f = facts(turn("Done.") + [pausedEvent(2), try prEvent(3, samplePR(state: .merged))])
      let reply = Verdict(state: .needsYou, reason: readTheReply)
      var idle = reply
      idle.replacedByTurn = true

      let v = Attention.shown(
        Verdict(state: .waiting, reason: pauseLine), f, now: later, acknowledgedMs: 1_000, messageStartsTurn: true,
        pausedBase: idle)

      #expect(v == reply)
      #expect(v.pauseWake == prMerged)
    }

    /// The state that `link_down` keeps is the pause's Waiting, which must not hide the woken item again.
    @Test(arguments: [true, false])
    func aLostHostKeepsAWokenItemInTheInbox(_ wokeFirst: Bool) {
      var s = pausedSession()
      s.host = "mini"
      let woke = touchRequest(9, wokeFirst ? 3 : 4)
      let down = event("link_down", wokeFirst ? 4 : 3, ["host": "mini"])
      let events = turn("Done.") + [pausedEvent(2)] + (wokeFirst ? [woke, down] : [down, woke])
      let f = SessionReplay.replaying(events, session: s).facts

      let v = pauseShown(s, f, at: later)

      #expect(f.unread?.state == .waiting)
      #expect(v == Verdict(state: .needsYou, reason: "mini is not connected"))
      #expect(v.pauseWake == newPrompt)
    }

    @Test(arguments: PausableItem.allCases)
    func aWokenSessionMarkedDoneIsDone(_ item: PausableItem) throws {
      let s = auditSummary(try item.wokenFacts(), session: item.session(pauseOf(), done: true), now: later)

      #expect(s.state == .done)
      #expect(s.reason == "marked done")
      #expect(!s.inPausedGroup)
    }
  }
}

// MARK: When the wake clears

extension PauseWakeTests {
  @Suite struct Clearing {
    /// A pausing session that a permission prompt woke, as card 3.
    static let wokenMidTurn: [Event] = [
      event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, touchCall), pausedEvent(2),
      touchRequest(3, 3),
    ]

    /// Expects the watch to stay with no wake, and the session to be hidden again.
    func expectCleared(_ events: [Event], sourceLocation: SourceLocation = #_sourceLocation) throws {
      try #require(facts(Self.wokenMidTurn).pauseWatch?.woke == newPrompt, sourceLocation: sourceLocation)
      let f = facts(Self.wokenMidTurn + events)
      expectNoWake(f, sourceLocation: sourceLocation)
      #expect(auditSummary(f, session: pausedSession(), now: later).inPausedGroup, sourceLocation: sourceLocation)
    }

    @Test(arguments: [
      event("answered", 4, ["card": 3, "behavior": "allow"]), event("dialog_closed", 4, ["card": 3, "allowed": true]),
      // No and Escape leave the prompt in the facts until the turn ends.
      event("dialog_closed", 4, ["card": 3]), event("PostToolUse", 4, touchCall),
    ])
    func eachAnswerEventAloneClearsTheWake(_ answer: Event) throws {
      try expectCleared([answer])
    }

    @Test func answeringThePromptInThePaneClearsTheWake() throws {
      try expectCleared([
        event("dialog_closed", 4, ["card": 3, "allowed": true]), event("PostToolUse", 5, touchCall),
        event("stopped", 6, ["reason": "paused"]),
      ])
    }

    @Test func answeringThePromptThroughItsCardClearsTheWake() throws {
      try expectCleared([
        event("answered", 4, ["card": 3, "behavior": "allow"]), event("card_closed", 5, ["card": 3]),
        event("PostToolUse", 6, touchCall), event("stopped", 7, ["reason": "paused"]),
      ])
    }

    @Test func acknowledgingTheItemClearsTheWake() throws {
      try expectCleared([ackEvent(4)])
    }

    @Test(arguments: ["you", "claude"])
    func aMessageFromTheUserOrAnotherSessionClearsAWakeWithNoOpenPrompt(_ by: String) throws {
      let woken = [pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE"))]
      try #require(try prFacts(readyPR(), then: woken).pauseWatch?.woke == ciFailed)

      let sent = event("sent", 5, ["text": "again", "by": .string(by)])

      expectNoWake(try prFacts(readyPR(), then: woken + [sent]))
    }

    /// The user's own prompt closes the permission prompt of the turn before it.
    @Test func aPromptThatTheUserTypesInThePaneClearsTheWake() throws {
      try expectCleared([event("UserPromptSubmit", 11, ["prompt": "go on"])])
    }

    // A prompt that nobody answered

    static let unanswering: [Event] = [
      // The hook timed out, and Claude Code's dialog stays open.
      event("card_closed", 4, ["card": 3]), event("card_closed", 4, ["card": 99]),
      event("sent", 4, ["text": "again", "by": "you"]), event("sent", 4, ["text": "again", "by": "claude"]),
    ]

    @Test(arguments: unanswering)
    func anActionThatLeavesThePromptOpenKeepsTheWake(_ e: Event) throws {
      let f = facts(Self.wokenMidTurn + [e])

      #expect(f.pauseWatch?.woke == newPrompt)
      #expect(f.pauseWatch?.wokeAt == 3)
      #expect(auditSummary(f, session: pausedSession(), now: later).state == .needsYou)
    }

    @Test(arguments: unanswering)
    func acknowledgingThePromptAfterwardHidesItForGood(_ e: Event) throws {
      try expectCleared([e, ackEvent(5), event("sent", 6, ["text": "more", "by": "claude"])])
    }

    @Test func aGroupMessageCardKeepsTheWakeWhileItIsOpen() throws {
      let woken = turn("Done.") + [pausedEvent(2), sendPending()]
      try #require(facts(woken).pauseWatch?.woke == newPrompt)

      let typed = woken + [event("UserPromptSubmit", 11, ["prompt": "go on"])]
      #expect(facts(typed).pauseWatch?.woke == newPrompt)
      expectNoWake(facts(typed + [sendDecided(7, "deny")]))
    }

    /// A claim only marks the card, so the user still has it open.
    @Test func aLocalStartCardKeepsTheWakeUntilItsDecision() throws {
      let woken = turn("Done.") + [pausedEvent(2), localStartProposed()]
      try #require(facts(woken).pauseWatch?.woke == newPrompt)
      #expect(facts(woken + [localStartClaimed()]).pauseWatch?.woke == newPrompt)

      for decision in localStartDecisions {
        expectNoWake(facts(woken + [localStartClaimed(), localStartDecided(21, decision)]))
      }
    }

    /// A dialog that Claude Code draws as it starts closes with its own event, both when the user answers it in the
    /// terminal and when claude exits there.
    @Test(
      arguments: [
        ("trust_dialog", "trust_closed", [:]), ("account_dialog", "account_closed", ["left": true]),
        ("account_dialog", "account_closed", [:]), ("servers_dialog", "servers_closed", [:]),
        ("trust_dialog", "trust_closed", ["left": true]), ("servers_dialog", "servers_closed", ["left": true]),
      ] as [(String, String, [String: JSON])])
    func theEndOfAStartupDialogClearsItsWake(_ dialog: String, _ closed: String, _ data: [String: JSON]) throws {
      // The dialog's card takes the id of its event.
      let shown = Event(
        id: 3, session: "s1", t: 3, kind: dialog, data: ["folder": "/tmp/x", "launch": 1, "prompt": "go"])
      let woken = [pausedEvent(2), shown]
      try #require(facts(woken).pauseWatch?.woke == newPrompt)

      let end = data.merging(["card": 3]) { $1 }

      expectNoWake(facts(woken + [event(closed, 4, end)]))
    }

    @Test func answeringOneOfTwoPromptsKeepsTheWakeUntilTheOtherIsAnswered() throws {
      let other = tool("Bash", ["command": "ls"])
      let one =
        Self.wokenMidTurn + [
          Event(id: 5, session: "s1", t: 5, kind: "PermissionRequest", data: .object(other)),
          event("answered", 6, ["card": 3, "behavior": "allow"]),
        ]
      #expect(facts(one).pauseWatch?.woke == newPrompt)

      expectNoWake(facts(one + [event("answered", 7, ["card": 5, "behavior": "allow"])]))
    }

    /// The prompt opened after the CI failure had already woken the session.
    @Test func aMessageAfterACIWakeKeepsItForThePromptThatIsStillOpen() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE")), touchRequest(9, 5),
          event("sent", 6, ["text": "again", "by": "claude"]),
        ])

      #expect(f.pauseWatch?.woke == newPrompt)
    }

    /// The user saw that prompt before the pause, so it never keeps the session in the Inbox.
    @Test func aPromptFromBeforeThePauseDoesNotKeepTheWake() throws {
      let woken = promptTurn(touchCall, touch) + [pausedEvent(3), sendPending()]
      try #require(facts(woken).pauseWatch?.woke == newPrompt)

      expectNoWake(facts(woken + [sendDecided(7, "deny", t: 11)]))
    }

    /// The session's other calls can finish while nobody has seen the failure.
    @Test func aFinishedCallKeepsACIWake() throws {
      let f = try prFacts(
        readyPR(),
        then: [pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE")), event("PostToolUse", 5, touchCall)])

      #expect(f.pauseWatch?.woke == ciFailed)
    }

    /// A subagent's call says nothing about the main session's prompt, which the end of the turn dropped.
    @Test func aSubagentsFinishedCallKeepsTheWake() {
      var call = touchCall
      call["agent_id"] = "agent-1"
      let events = Self.wokenMidTurn + [event("stopped", 4, ["reason": "paused"]), event("PostToolUse", 5, call)]

      #expect(facts(events).pauseWatch?.woke == newPrompt)
    }

    @Test(arguments: [
      event("sent", 4, ["text": "Switchboard: go on", "by": "sbd"]),
      event("Stop", 4, ["last_assistant_message": "Done again."]), event("unack", 4),
      event("wait", 4, ["wait": ["id": "w1", "kind": "manual", "created": 0, "then": "notify"]]), event("done", 4),
      event("Notification", 4, ["notification_type": "sb_test"]), event("stopped", 4, ["reason": "paused"]),
      event("pause-denied", 4, ["tool_use_id": "b2"]),
      // An edit of the pause's reminder or answer changes the pause in place.
      event("pause-reminder", 4, ["at": 900_000, "by": "you"]),
      event("pause-reminder", 4, ["clear": true, "by": "you"]),
      event("pause-keep-waiting", 4, ["ts": "1700000001.000200"]), event("pause-judged", 4, ["reason": "no"]),
    ])
    func otherEventsKeepTheWake(_ e: Event) {
      #expect(facts(Self.wokenMidTurn + [e]).pauseWatch?.woke == newPrompt)
    }

    @Test(arguments: [
      ackEvent(5), event("answered", 5, ["card": 9, "behavior": "allow"]), event("dialog_closed", 5, ["card": 9]),
    ])
    func aNewPromptAfterAClearedWakeWakesItAgain(_ clearing: Event) throws {
      let cleared = turn("Done.") + [pausedEvent(2), touchRequest(9, 3), clearing]
      try #require(facts(cleared).pauseWatch != nil)
      try #require(facts(cleared).pauseWatch?.woke == nil)

      #expect(facts(cleared + [touchRequest(12, 6)]).pauseWatch?.woke == newPrompt)
    }

    @Test func aMergeAfterAClearedCIWakeWakesItForTheMerge() throws {
      let f = try prFacts(
        readyPR(),
        then: [
          pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE")), ackEvent(5),
          try prEvent(6, samplePR(state: .merged)),
        ])

      #expect(f.pauseWatch?.woke == prMerged)
    }

    /// The checks still fail after the user acted, so the same failure is not a new one.
    @Test func theSameFailureReadAgainAfterAClearedWakeDoesNotWakeIt() throws {
      var retitled = readyPR(checks: "FAILURE")
      retitled.title = "a new title"

      let f = try prFacts(
        readyPR(),
        then: [
          pausedEvent(3), try prEvent(4, readyPR(checks: "FAILURE")), ackEvent(5), try prEvent(6, retitled),
        ])

      expectNoWake(f)
    }

    // A watch that hasn't woken

    @Test(arguments: [
      event("sent", 4, ["text": "more", "by": "you"]),
      event("PreToolUse", 4, tool("Bash", ["command": "ls"], id: "t1")),
      ackEvent(4), event("answered", 4, ["card": 3, "behavior": "allow"]), event("card_closed", 4, ["card": 3]),
      event("dialog_closed", 4, ["card": 3, "allowed": true]),
    ])
    func theUsersActionsKeepAWatchThatHasNotWoken(_ e: Event) {
      let events = promptTurn(touchCall, touch) + [pausedEvent(3), e]

      expectNoWake(facts(events))
      #expect(facts(events + [touchRequest(12, 5)]).pauseWatch?.woke == newPrompt)
    }
  }
}

// MARK: The Acknowledge layer runs after the wake

extension PauseWakeTests {
  @Suite struct WithAnAcknowledgment {
    /// The second failure gives the reason that the user acknowledged, and it is a new failure.
    @Test func theSameReasonAfterAnAcknowledgmentWakesItUnacknowledged() throws {
      let failing = readyPR(checks: "FAILURE")
      let woken = try prFacts(readyPR(), then: [pausedEvent(3), try prEvent(4, failing)])
      let shown = Attention.unpaused(session(), woken, now: later)
      let ack = event("ack", 5, try #require(try JSON(encoding: Acknowledgment(shown, woken)).object))
      let f = try prFacts(
        readyPR(),
        then: [pausedEvent(3), try prEvent(4, failing), ack, try prEvent(6, readyPR()), try prEvent(7, failing)])

      let v = pauseShown(pausedSession(), f, at: 10)

      #expect(v.state == .needsYou)
      #expect(!v.acknowledged)
      #expect(v.pauseWake == ciFailed)
    }

    @Test func anAcknowledgmentFromBeforeThePauseDoesNotHideTheWokenItem() throws {
      let f = facts(turn("Done.") + [ackEvent(2), pausedEvent(3), touchRequest(9, 4)])

      let v = pauseShown(pausedSession(), f, at: later)

      #expect(v.state == .needsYou)
      #expect(!v.acknowledged)
      #expect(v.pauseWake == newPrompt)
    }

    @Test func aHiddenPauseWithAnAcknowledgmentIsNotMarkedAcknowledged() {
      let f = facts(turn("Done.") + [pausedEvent(2), ackEvent(3)])

      let v = pauseShown(pausedSession(), f, at: later)

      #expect(v == Verdict(state: .waiting, reason: pauseLine))
      #expect(!v.acknowledged)
    }
  }
}

// MARK: sbd's own rules read the paused verdict

extension PauseWakeTests {
  @Suite struct DisplayOnly {
    @Test(arguments: PausableItem.allCases)
    func evaluateGivesAWokenSessionItsPausedVerdict(_ item: PausableItem) throws {
      let f = try item.wokenFacts()
      try #require(f.pauseWatch?.woke != nil)

      let v = Attention.evaluate(item.session(pauseOf()), f, now: later)

      #expect(v == Verdict(state: .waiting, reason: pauseLine))
      #expect(v.pauseWake == nil)
    }

    @Test(arguments: PausableItem.allCases)
    func trackKeepsAWokenSessionInWaiting(_ item: PausableItem) throws {
      var f = try item.wokenFacts()
      try #require(f.pauseWatch?.woke != nil)

      Attention.track(item.session(pauseOf()), &f, now: later)

      #expect(f.lastState == .waiting)
    }

    @Test func autoContinueHoldsBackAWokenSessionThatShowsClaudeCanContinue() throws {
      let s = PausableItem.offer.session(pauseOf())
      let f = try PausableItem.offer.wokenFacts()
      try #require(pauseShown(s, f, at: later).state == .canContinue)

      let input = AutoContinueInput(
        session: s, facts: f, verdict: Attention.evaluate(s, f, now: later), now: later)

      #expect(AutoContinue.blocker(input) == "not in Claude can continue")
    }
  }
}

// MARK: The Board audit

extension PauseWakeTests {
  @Suite struct Audit {
    func hasPausedColumnFinding(_ s: SessionSummary) -> Bool {
      InboxAudit.check(s).contains { $0.check == .pausedColumn }
    }

    @Test(arguments: PausableItem.allCases)
    func aWokenCardHasNoPausedColumnFinding(_ item: PausableItem) throws {
      let woken = auditSummary(try item.wokenFacts(), session: item.session(pauseOf()), now: later)
      try #require(woken.pauseWake != nil)

      #expect(!hasPausedColumnFinding(woken))
    }

    /// The Board puts a woken session that works In progress, as it does without the pause.
    @Test func aWokenWorkingCardHasNoPausedColumnFinding() throws {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(1),
        try prEvent(2, readyPR(checks: "FAILURE")),
      ])
      let s = auditSummary(f, session: pausedSession(), now: later)
      try #require(s.state == .working)
      try #require(s.board?.column == .inProgress)

      #expect(!hasPausedColumnFinding(s))
    }
  }
}

// MARK: The note

extension PauseWakeTests {
  @Suite struct Note {
    func summary(reason: String = readTheReply, triage: TriageItem? = nil, woke: String? = nil) -> SessionSummary {
      var s = SessionSummary(
        id: "s1", name: "t", cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: "uuid", state: .needsYou,
        reason: reason, since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false, lastReply: nil,
        waits: [], notes: [])
      s.triage = triage
      s.pause = pauseOf()
      s.pauseWake = woke
      return s
    }

    func conflictItem() throws -> TriageItem {
      let f = try prFacts(readyPR(mergeable: .conflicting))
      return try #require(Triage.item(f, Attention.evaluate(session(), f, now: later), kind: .work))
    }

    @Test func aPauseThatHasNotWokenHasNoNote() {
      #expect(summary().inboxTitle == readTheReply)
      #expect(summary().reasonLine == readTheReply)
    }

    @Test(arguments: [newPrompt, ciFailed, prMerged])
    func theInboxTitleAndTheReasonLineNameWhyItWoke(_ why: String) {
      let line = "\(readTheReply) (paused, woke: \(why))"

      #expect(summary(woke: why).inboxTitle == line)
      #expect(summary(woke: why).reasonLine == line)
    }

    @Test func theNoteFollowsTheItemsTitle() throws {
      let item = try conflictItem()

      #expect(summary(triage: item, woke: ciFailed).inboxTitle == "\(item.title) (paused, woke: CI failed)")
    }

    @Test func theNoteFollowsTheAcknowledgment() {
      var s = summary(woke: ciFailed)
      s.acknowledged = true

      #expect(s.reasonLine == "\(readTheReply) (acknowledged) (paused, woke: CI failed)")
    }

    @Test func theNoteIsNotCutWithALongTitle() {
      let long = String(repeating: "x", count: 3 * Triage.titleLength)

      #expect(summary(reason: long, woke: ciFailed).inboxTitle.hasSuffix("(paused, woke: CI failed)"))
    }

    @Test func theSummaryCarriesTheWakeUnderItsWireName() throws {
      let json = try JSON(encoding: summary(woke: ciFailed))

      #expect(json["pauseWake"] == "CI failed")
      #expect(try JSON(encoding: summary())["pauseWake"] == nil)
    }
  }
}
