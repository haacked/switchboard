import Testing

@testable import SwitchboardCore

/// The end of the snooze in most tests. Every event comes before it unless the test says otherwise.
private let end: Int64 = 1_000_000
/// A time while the snooze runs.
private let during: Int64 = 500_000

private func snooze(_ t: Int64, until: Int64 = end) -> Event {
  event("snooze", t, ["until": .number(Double(until))])
}

private func prompt(_ t: Int64, _ text: String = "go") -> Event {
  event("UserPromptSubmit", t, ["prompt": .string(text)])
}

private func stop(_ t: Int64) -> Event { event("Stop", t, ["last_assistant_message": "Done."]) }

private func permissionRequest(_ t: Int64) -> Event {
  Event(id: t, session: "s1", t: t, kind: "PermissionRequest", data: .object(touch))
}

private func checks(_ t: Int64, _ checks: String) throws -> Event { try prEvent(t, samplePR(checks: checks)) }
private func merged(_ t: Int64) throws -> Event { try prEvent(t, samplePR(state: .merged)) }

private func runningEnd(_ events: [Event], at now: Int64 = during) -> Int64? {
  SnoozeMigration.runningEnd(events, at: now)
}

/// `SnoozeMigration.runningEnd` decides which snoozes of an older sbd become pauses. That sbd ended a snooze for good
/// on a new prompt, a CI failure, or a merge, so a pause after one of them would hide an item that you already saw.
@Suite struct SnoozeMigrationTests {
  /// An event that ended a running snooze early, after the events that come before the snooze.
  enum Wake: CaseIterable, Sendable {
    case prompt, question, ciFailed, merged

    func events() throws -> [Event] {
      let before = [SwitchboardCoreTests.prompt(0), stop(1), try checks(2, "SUCCESS"), snooze(3)]
      switch self {
      case .prompt: return before + [permissionRequest(4)]
      case .question: return before + [event("PreToolUse", 4, ask())]
      case .ciFailed: return before + [try checks(4, "FAILURE")]
      case .merged: return before + [try SwitchboardCoreTests.merged(4)]
      }
    }
  }

  @Test func aRunningSnoozeGivesItsEnd() {
    #expect(runningEnd([prompt(0), stop(1), snooze(2)]) == end)
  }

  @Test func aLogWithoutASnoozeGivesNoEnd() {
    #expect(runningEnd([prompt(0), stop(1)]) == nil)
  }

  @Test(arguments: Wake.allCases)
  func aWakeEndsTheSnooze(_ wake: Wake) throws {
    #expect(runningEnd(try wake.events()) == nil)
  }

  @Test(arguments: Wake.allCases)
  func aWakeThatYouActedOnStillEndsTheSnooze(_ wake: Wake) throws {
    let acted = [event("ack", 5), prompt(6, "carry on"), stop(7)]

    #expect(runningEnd(try wake.events() + acted) == nil)
  }

  @Test(arguments: Wake.allCases)
  func aSnoozeAfterAWakeRuns(_ wake: Wake) throws {
    #expect(runningEnd(try wake.events() + [snooze(5, until: end + 1)]) == end + 1)
  }

  // MARK: A trigger that held at the snooze

  @Test func aPromptThatWasOpenDoesNotEndTheSnooze() {
    let read = event("PreToolUse", 4, tool("Read", ["file_path": "/a"], id: "r1"))

    #expect(runningEnd(promptTurn(touchCall, touch) + [snooze(3), read]) == end)
  }

  @Test func checksThatWereFailingDoNotEndTheSnooze() throws {
    #expect(runningEnd([prompt(0), stop(1), try checks(2, "FAILURE"), snooze(3), try checks(4, "FAILURE")]) == end)
  }

  @Test func checksThatWereFailingEndTheSnoozeOnceTheyPassAndFailAgain() throws {
    let log = [
      prompt(0), stop(1), try checks(2, "FAILURE"), snooze(3), try checks(4, "SUCCESS"), try checks(5, "FAILURE"),
    ]

    #expect(runningEnd(log) == nil)
  }

  @Test func aPRThatHadMergedDoesNotEndTheSnooze() throws {
    #expect(runningEnd([prompt(0), stop(1), try merged(2), snooze(3), try merged(4)]) == end)
  }

  // MARK: What you do during the snooze

  @Test func aMessageDoesNotEndTheSnooze() {
    #expect(runningEnd([prompt(0), stop(1), snooze(2), prompt(3, "more"), stop(4), event("ack", 5)]) == end)
  }

  @Test(arguments: ["unsnooze", "paused", "unpaused"])
  func aKindThatEndsASnoozeEndsIt(_ kind: String) {
    #expect(runningEnd([prompt(0), stop(1), snooze(2), event(kind, 3)]) == nil)
  }

  // MARK: The end time

  @Test func theSnoozeRunsUntilTheMillisecondOfItsEnd() {
    #expect(runningEnd([snooze(0)], at: end - 1) == end)
    #expect(runningEnd([snooze(0)], at: end) == nil)
  }

  @Test func aSnoozeEventWithoutAnEndChangesNothing() {
    #expect(runningEnd([event("snooze", 0)]) == nil)
    #expect(runningEnd([snooze(0), event("snooze", 1)]) == end)
  }

  /// A host stamps its hooks with its own clock, which can run ahead of this Mac's.
  @Test func anEventPastTheEndEndsTheSnoozeOnlyWhenYouActedOrATurnStarted() throws {
    let log = [prompt(0), stop(1), snooze(2)]

    #expect(runningEnd(log + [try checks(end, "FAILURE")]) == end)
    #expect(runningEnd(log + [prompt(end)]) == nil)
    #expect(runningEnd(log + [event("ack", end)]) == nil)
  }

  /// `Service.migrateSnoozes` reads the whole log only when the events of `kinds` alone give an end.
  @Test func theKindsAloneGiveAnEndWheneverTheWholeLogDoes() throws {
    let wakes = try Wake.allCases.map { try $0.events() }
    let logs = wakes + wakes.map { $0 + [snooze(5)] } + [[prompt(0), snooze(1), prompt(2)]]

    for log in logs where runningEnd(log) != nil {
      #expect(runningEnd(log.filter { SnoozeMigration.kinds.contains($0.kind) }) == runningEnd(log))
    }
  }
}
