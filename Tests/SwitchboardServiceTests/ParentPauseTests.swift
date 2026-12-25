import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// A `try` inside `#expect` fails to compile in these closures. Each check therefore binds the thrown value first.

private func work(_ id: String, parent: String? = nil, host: String? = nil) -> Session {
  var s = Session(id: id, name: id, cwd: "/srv/repo", claudeSessionId: "c-\(id)", created: 5)
  s.started = true
  s.parent = parent
  s.host = host
  return s
}

private func pausePR(checks: String = "SUCCESS", number: Int = 42) -> PullRequest {
  PullRequest(
    id: "PR_\(number)", number: number, url: "https://github.com/o/r/pull/\(number)", repo: "o/r", title: "Title",
    checks: checks)
}

/// A service that holds `sessions`, in its entries and in its store.
private func withPausable(_ sessions: [Session], _ body: (Service) throws -> Void) throws {
  // A resume that a missing guard lets through runs no claude or tmux on this Mac.
  let config: [String: JSON] = [
    "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "triage": ["enabled": false],
  ]
  let hosts: [String: JSON] = ["mini": ["kind": "ssh", "destination": .string(LinkBench.destination)]]
  try withHostService(hosts: hosts, config: config) { service, _ in
    try service.queue.sync {
      for s in sessions {
        service.entries[s.id] = Service.Entry(session: s)
        try service.store.save(s)
      }
    }
    try body(service)
  }
}

extension Service {
  fileprivate func log(_ id: String, _ kind: String, _ data: JSON = [:]) {
    queue.sync { _ = record(id, kind, data) }
  }

  /// A turn that ended with a reply, so the session needs you.
  fileprivate func finishTurn(_ id: String, reply: String = "Done.") {
    log(id, "UserPromptSubmit", ["prompt": "go"])
    log(id, "Stop", ["last_assistant_message": .string(reply)])
  }

  fileprivate func readPR(_ id: String, _ pr: PullRequest) throws {
    log(id, "pr", ["pr": try JSON(encoding: pr), "comments": []])
  }

  /// Pauses the session as the `pause` op does, without stopping a claude.
  fileprivate func setPause(_ id: String, remindAt: Int64? = nil, until: Wait? = nil) throws {
    let pause = Pause(by: .you, since: 1, until: until, remindAt: remindAt)
    let data = try JSON(encoding: pause)
    try queue.sync {
      try update(id) { $0.pause = pause }
      _ = record(id, "paused", data)
    }
  }

  /// Ends the pause as the `resume` op does, without starting claude.
  fileprivate func endPause(_ id: String) throws {
    try queue.sync {
      try update(id) { $0.pause = nil }
      _ = record(id, "unpaused", ["by": "you"])
    }
  }

  fileprivate func markDone(_ id: String) throws {
    try queue.sync {
      try update(id) { $0.done = true }
      _ = record(id, "done")
    }
  }

  /// The child lines of the digest that `parent` gets with its next prompt. Reading it counts the lines as heard.
  fileprivate func heardLines(_ parent: String) -> [String] {
    queue.sync {
      (digest(parent, now: nowMs()) ?? "").split(separator: "\n").map(String.init).filter { $0.hasPrefix("- ") }
    }
  }

  fileprivate func childMark(_ id: String) -> ChildMark? { queue.sync { parentNotices.marks[id] } }

  fileprivate func session(_ id: String) -> Session? { queue.sync { entries[id]?.session } }

  fileprivate func facts(_ id: String) -> SessionFacts? { queue.sync { entries[id]?.facts } }

  fileprivate func shownSummary(_ id: String) -> SessionSummary { queue.sync { summary(id) } }

  fileprivate func resolveWaits() { queue.sync { resolveDueWaits(now: nowMs()) } }

  fileprivate func kinds(_ id: String) throws -> [String] {
    try queue.sync { try store.events(session: id) }.map(\.kind)
  }

  /// Pauses `id`, whose PR's checks passed, and then fails them.
  fileprivate func wakeWithCI(_ id: String, remindAt: Int64? = nil) throws {
    finishTurn(id)
    try readPR(id, pausePR())
    try setPause(id, remindAt: remindAt)
    try readPR(id, pausePR(checks: "FAILURE"))
  }
}

/// How a paused session shows. Each one stays paused.
enum PausedShape: String, CaseIterable, Sendable {
  case hidden, woken, due
}

/// What a parent and a wait learn about a paused session, and what a wake leaves alone. The suites nest under one
/// name, so `--filter ParentPauseTests` runs them all.
@Suite struct ParentPauseTests {
  /// Puts the session into the shape.
  static func pause(_ service: Service, _ id: String, _ shape: PausedShape) throws {
    switch shape {
    case .hidden:
      service.finishTurn(id)
      try service.setPause(id)
    case .woken: try service.wakeWithCI(id)
    case .due:
      service.finishTurn(id)
      try service.setPause(id, remindAt: 1)
    }
  }
}

// MARK: The parent's digest

extension ParentPauseTests {
  @Suite struct Digest {
    @Test(.timeLimit(.minutes(1)), arguments: PausedShape.allCases, [nil, "mini"])
    func aPausedChildGivesItsParentNoLineAndKeepsItsMark(_ shape: PausedShape, _ host: String?) throws {
      try withPausable([work("p", host: host), work("kid", parent: "p", host: host)]) { service in
        service.log("kid", "UserPromptSubmit", ["prompt": "go"])
        _ = service.heardLines("p")
        let heard = try #require(service.childMark("kid"))

        try ParentPauseTests.pause(service, "kid", shape)
        let lines = service.heardLines("p")

        #expect(lines.isEmpty)
        #expect(service.childMark("kid") == heard)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aSiblingThatIsNotPausedIsStillReported() throws {
      try withPausable([work("p"), work("kid", parent: "p"), work("sibling", parent: "p")]) { service in
        try ParentPauseTests.pause(service, "kid", .due)
        service.finishTurn("sibling")

        let lines = service.heardLines("p")

        #expect(lines.count == 1)
        #expect(lines.first?.contains("sibling") == true)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aPausedChildThatIsMarkedDoneIsReportedAsDone() throws {
      try withPausable([work("p"), work("kid", parent: "p")]) { service in
        service.finishTurn("kid")
        _ = service.heardLines("p")
        try service.setPause("kid")
        _ = service.heardLines("p")

        try service.markDone("kid")
        let lines = service.heardLines("p")

        #expect(lines.count == 1)
        #expect(service.childMark("kid")?.state == .done)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aChildThatIsBackInTheHeardStateAfterItsResumeGivesNoLine() throws {
      try withPausable([work("p"), work("kid", parent: "p")]) { service in
        service.finishTurn("kid")
        try #require(service.heardLines("p").count == 1)
        try service.setPause("kid")
        _ = service.heardLines("p")

        try service.endPause("kid")
        let lines = service.heardLines("p")

        #expect(lines.isEmpty)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aPROpenedDuringThePauseIsReportedAfterTheResume() throws {
      try withPausable([work("p"), work("kid", parent: "p")]) { service in
        service.finishTurn("kid")
        _ = service.heardLines("p")
        try service.setPause("kid")
        try service.readPR("kid", pausePR())
        let during = service.heardLines("p")

        try service.endPause("kid")
        let after = service.heardLines("p")

        #expect(during.isEmpty)
        #expect(after.count == 1)
        #expect(after.first?.contains("https://github.com/o/r/pull/42") == true)
      }
    }
  }
}

extension ParentPauseTests {
  /// The children that `summary set` names to a parent whose card asks the user.
  @Suite struct CardChildren {
    private static func named(_ service: Service) throws -> [String?]? {
      let card: JSON = [
        "summary": "It did the work.\nIt needs your choice.",
        "options": [
          ["label": "Merge it", "action": "send", "message": "merge it"],
          ["label": "Hold it", "action": "send", "message": "hold it"],
        ],
      ]
      let request = Request(op: "summary-set", args: ["session": "p", "card": card])
      let response = try service.triageRequest(request, origin: .mac, caller: .inProcess, hookGone: { false })
      return response.result?["childItems"]?.array?.map { $0["session"]?.string }
    }

    @Test(.timeLimit(.minutes(1)), arguments: PausedShape.allCases)
    func aPausedChildIsNotNamedToItsParent(_ shape: PausedShape) throws {
      try withPausable([work("p"), work("kid", parent: "p"), work("sibling", parent: "p")]) { service in
        service.finishTurn("p")
        service.finishTurn("sibling")
        try ParentPauseTests.pause(service, "kid", shape)
        let during = try Self.named(service)

        try service.endPause("kid")
        let after = try Self.named(service)

        #expect(during == ["sibling"])
        #expect(after == ["kid", "sibling"])
      }
    }
  }
}

extension ParentPauseTests {
  @Suite struct SeededMarks {
    /// sbd seeds each child's mark at startup, and a paused child must not seed the pause's Waiting.
    @Test(.timeLimit(.minutes(1)), arguments: [PausedShape.hidden, .due])
    func aRestartDuringThePauseGivesNoLineAfterTheResume(_ shape: PausedShape) throws {
      try withPausable([work("p"), work("kid", parent: "p")]) { service in
        try ParentPauseTests.pause(service, "kid", shape)
        service.queue.sync { service.seedParentMarks(now: nowMs()) }

        try service.endPause("kid")
        let lines = service.heardLines("p")

        #expect(lines.isEmpty)
      }
    }
  }
}

// MARK: Waits on a paused session

extension ParentPauseTests {
  @Suite struct SessionWaits {
    static func wait(for state: AttentionState?) -> Wait {
      Wait(
        id: "w1", kind: .session, session: Wait.SessionTarget(id: "kid", name: "kid"), state: state, created: 0,
        then: .notify)
    }

    /// The state that `lastState` gives the paused target, so only the pause keeps the wait open.
    static func state(of shape: PausedShape) -> AttentionState { shape == .due ? .needsYou : .waiting }

    @Test(.timeLimit(.minutes(1)), arguments: PausedShape.allCases)
    func aWaitStaysOpenWhileItsTargetIsPaused(_ shape: PausedShape) throws {
      try withPausable([work("p"), work("kid")]) { service in
        try ParentPauseTests.pause(service, "kid", shape)
        try #require(service.facts("kid")?.lastState == Self.state(of: shape))
        try service.queue.sync { try service.update("p") { $0.waits = [Self.wait(for: Self.state(of: shape))] } }

        service.resolveWaits()

        #expect(service.session("p")?.waits?.map(\.id) == ["w1"])
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aWaitSettlesWhenItsTargetIsNotPaused() throws {
      try withPausable([work("p"), work("kid")]) { service in
        service.finishTurn("kid")
        try service.queue.sync { try service.update("p") { $0.waits = [Self.wait(for: .needsYou)] } }

        service.resolveWaits()

        #expect(service.session("p")?.waits?.isEmpty == true)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aWaitSettlesAfterItsTargetsResume() throws {
      try withPausable([work("p"), work("kid")]) { service in
        try ParentPauseTests.pause(service, "kid", .hidden)
        try service.queue.sync { try service.update("p") { $0.waits = [Self.wait(for: .needsYou)] } }
        service.resolveWaits()
        try #require(service.session("p")?.waits?.count == 1)

        try service.endPause("kid")
        service.resolveWaits()

        #expect(service.session("p")?.waits?.isEmpty == true)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aWaitSettlesWhenItsPausedTargetIsMarkedDone() throws {
      try withPausable([work("p"), work("kid")]) { service in
        try ParentPauseTests.pause(service, "kid", .hidden)
        try service.queue.sync { try service.update("p") { $0.waits = [Self.wait(for: .done)] } }

        try service.markDone("kid")
        service.resolveWaits()

        #expect(service.session("p")?.waits?.isEmpty == true)
      }
    }

    @Test(.timeLimit(.minutes(1)), arguments: PausedShape.allCases)
    func aPauseConditionStaysUnmetWhileItsTargetIsPaused(_ shape: PausedShape) throws {
      try withPausable([work("p"), work("kid")]) { service in
        try ParentPauseTests.pause(service, "kid", shape)
        try #require(service.facts("kid")?.lastState == Self.state(of: shape))
        try service.setPause("p", until: Self.wait(for: Self.state(of: shape)))

        service.resolveWaits()

        #expect(service.session("p")?.pause?.until?.id == "w1")
        let kinds = try service.kinds("p")
        #expect(!kinds.contains("unpaused"))
      }
    }
  }
}

// MARK: A woken session stays paused

extension ParentPauseTests {
  @Suite struct Woken {
    @Test(.timeLimit(.minutes(1)))
    func theSummaryShowsTheUnpausedStateAndTheReasonItWoke() throws {
      try withPausable([work("s1")]) { service in
        try service.wakeWithCI("s1")

        let s = service.shownSummary("s1")

        #expect(s.state == .needsYou)
        #expect(s.pauseWake == "CI failed")
        #expect(s.since == service.facts("s1")?.pauseWatch?.wokeAt)
        #expect(s.pause != nil)
        #expect(!s.inPausedGroup)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aPausedSessionThatDidNotWakeStaysInThePausedGroup() throws {
      try withPausable([work("s1")]) { service in
        try ParentPauseTests.pause(service, "s1", .hidden)

        let s = service.shownSummary("s1")

        #expect(s.state == .waiting)
        #expect(s.pauseWake == nil)
        #expect(s.inPausedGroup)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aDuePauseShowsItsDueLineAndNoWake() throws {
      try withPausable([work("s1")]) { service in
        try service.wakeWithCI("s1", remindAt: 1)
        try #require(service.facts("s1")?.pauseWatch?.woke == "CI failed")

        let s = service.shownSummary("s1")

        #expect(s.pauseDue == .reminder)
        #expect(s.pauseWake == nil)
      }
    }

    /// The live cap, the Manager's counts, and session waits read `lastState`.
    @Test(.timeLimit(.minutes(1)))
    func theWakeLeavesTheTrackedStateWaiting() throws {
      try withPausable([work("s1")]) { service in
        try service.wakeWithCI("s1")

        #expect(service.facts("s1")?.pauseWatch?.woke == "CI failed")
        #expect(service.facts("s1")?.lastState == .waiting)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aMessageToAWokenSessionIsHeldAndStartsNothing() throws {
      try withPausable([work("s1")]) { service in
        try service.wakeWithCI("s1")
        try #require(service.facts("s1")?.pauseWatch?.woke == "CI failed")

        let reply = service.handleOnLargeStack(Request(op: "send", args: ["session": "s1", "text": "go on"]))

        #expect(reply.ok, "\(reply)")
        #expect(reply.result?["delivery"]?.string == "queued")
        #expect(reply.result?["held"]?.string == "Paused by you")
        #expect(service.queue.sync { service.entries["s1"]?.pending.map(\.text) } == ["go on"])
        #expect(service.session("s1")?.pause != nil)
        let kinds = try service.kinds("s1")
        #expect(!kinds.contains { ["unpaused", "started", "resumed"].contains($0) }, "\(kinds)")
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func acknowledgingAWokenItemPutsItBackInThePausedGroup() throws {
      try withPausable([work("s1")]) { service in
        try service.wakeWithCI("s1")

        let reply = service.handleOnLargeStack(Request(op: "ack", args: ["session": "s1"]))

        #expect(reply.ok, "\(reply)")
        let s = service.shownSummary("s1")
        #expect(s.inPausedGroup)
        #expect(s.pauseWake == nil)
        #expect(s.pause != nil)
      }
    }

    /// Ready to merge after a wake: the checks failed during the pause and then passed.
    func wakeReadyToMerge(_ service: Service) throws {
      service.finishTurn("s1")
      var ready = pausePR()
      ready.mergeable = .mergeable
      ready.defaultBranch = "main"
      ready.base = "main"
      ready.trunkConfig = false
      ready.mergeQueue = false
      ready.reviewDecision = .approved
      ready.reviewDecisionRead = true
      try service.readPR("s1", ready)
      try service.setPause("s1")
      var failing = ready
      failing.checks = "FAILURE"
      try service.readPR("s1", failing)
      try service.readPR("s1", ready)
      try #require(service.shownSummary("s1").state == .readyToMerge)
    }

    /// The merge card's Acknowledge is a `merge` request with `dismiss`.
    @Test(.timeLimit(.minutes(1)))
    func acknowledgingAWokenMergeCardHidesItAgain() throws {
      try withPausable([work("s1")]) { service in
        try wakeReadyToMerge(service)

        let reply = service.handleOnLargeStack(Request(op: "merge", args: ["session": "s1", "dismiss": true]))

        #expect(reply.ok, "\(reply)")
        #expect(service.shownSummary("s1").inPausedGroup)
      }
    }

    /// The review card's Acknowledge is a `review` request with `dismiss`.
    @Test(.timeLimit(.minutes(1)))
    func acknowledgingAWokenReviewCardHidesItAgain() throws {
      try withPausable([work("s1")]) { service in
        service.finishTurn("s1")
        var unreviewed = pausePR()
        unreviewed.base = "main"
        unreviewed.defaultBranch = "main"
        unreviewed.mergeable = .mergeable
        unreviewed.trunkConfig = false
        unreviewed.reviewDecision = .reviewRequired
        unreviewed.reviewDecisionRead = true
        unreviewed.reviewRequests = []
        try service.readPR("s1", unreviewed)
        try service.setPause("s1")
        var failing = unreviewed
        failing.checks = "FAILURE"
        try service.readPR("s1", failing)
        try service.readPR("s1", unreviewed)
        try #require(service.shownSummary("s1").reason == "#42 is ready for review")
        #expect(!service.handleOnLargeStack(Request(op: "review", args: ["session": "s1", "reviewers": ["ann"]])).ok)
        let kinds = try service.kinds("s1")
        #expect(!kinds.contains(ReviewRequestAttempt.event))

        let reply = service.handleOnLargeStack(Request(op: "review", args: ["session": "s1", "dismiss": true]))

        #expect(reply.ok, "\(reply)")
        #expect(service.shownSummary("s1").inPausedGroup)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aWokenSessionStillRefusesAMerge() throws {
      try withPausable([work("s1")]) { service in
        try wakeReadyToMerge(service)

        let reply = service.handleOnLargeStack(Request(op: "merge", args: ["session": "s1"]))

        #expect(!reply.ok)
        let kinds = try service.kinds("s1")
        #expect(!kinds.contains("merge"))
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aHiddenSessionRefusesAnAcknowledgment() throws {
      try withPausable([work("s1")]) { service in
        // The second pause ends the wake. Without the pause, this session would accept both requests.
        try wakeReadyToMerge(service)
        try service.setPause("s1")
        try #require(service.shownSummary("s1").inPausedGroup)

        #expect(!service.handleOnLargeStack(Request(op: "ack", args: ["session": "s1"])).ok)
        #expect(!service.handleOnLargeStack(Request(op: "merge", args: ["session": "s1", "dismiss": true])).ok)
      }
    }

    /// The wake's reason would tell a host about a PR that it may not read.
    @Test(.timeLimit(.minutes(1)))
    func aHostThatMayNotReadThePRSeesNoWakeFromIt() throws {
      try withPausable([work("s1")]) { service in
        try service.wakeWithCI("s1")
        let facts = try #require(service.facts("s1"))

        #expect(facts.withoutGitHub.pauseWatch != nil)
        #expect(facts.withoutGitHub.pauseWatch?.woke == nil)
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aHostSeesAWakeFromAPrompt() throws {
      try withPausable([work("s1")]) { service in
        service.log("s1", "UserPromptSubmit", ["prompt": "go"])
        try service.setPause("s1")
        service.log("s1", "PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "touch x"]])

        #expect(service.facts("s1")?.withoutGitHub.pauseWatch?.woke == "a new prompt")
      }
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewReminderKeepsTheWake() throws {
      try withPausable([work("s1")]) { service in
        try service.wakeWithCI("s1")

        let reply = service.handleOnLargeStack(Request(op: "pause-reminder", args: ["session": "s1", "at": "5d"]))

        #expect(reply.ok, "\(reply)")
        #expect(service.shownSummary("s1").pauseWake == "CI failed")
      }
    }

    /// sbd folds the PreToolUse before it denies the call, and the user never sees the question.
    @Test(.timeLimit(.minutes(1)))
    func aQuestionThatThePauseDeniesDoesNotWakeIt() throws {
      try withPausable([work("s1")]) { service in
        service.log("s1", "UserPromptSubmit", ["prompt": "go"])
        try service.setPause("s1")
        let payload: JSON = [
          "hook_event_name": "PreToolUse", "session_id": "c-s1", "tool_name": "AskUserQuestion", "tool_use_id": "q1",
          "tool_input": [
            "questions": [
              [
                "question": "Which database?", "header": "DB", "multiSelect": false,
                "options": [["label": "Postgres", "description": "a"], ["label": "SQLite", "description": "b"]],
              ]
            ]
          ],
        ]

        _ = try service.queue.sync { try service.hook(["session": "s1", "payload": payload], stamp: nil) }

        let kinds = try service.kinds("s1")
        #expect(kinds.contains("pause-denied"))
        #expect(service.facts("s1")?.pauseWatch != nil)
        #expect(service.facts("s1")?.pauseWatch?.woke == nil)
        #expect(service.shownSummary("s1").inPausedGroup)
      }
    }
  }
}
