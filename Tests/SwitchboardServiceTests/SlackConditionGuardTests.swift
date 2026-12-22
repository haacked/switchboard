import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let slackRoot = "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"

/// A thread in another channel, which a probe could have read in place of the request's.
private let otherThread = SlackThreadRef(
  target: LinkTarget.parse("https://example.slack.com/archives/C0EXAMPLE02/p1794965000000100")!)!

private struct NoBudget: QuotaBudget {
  func hasBudget(account: String) -> Bool { false }
  func loginWorks(account: String, since: Int64) -> Bool { true }
}

/// A `Service` in a temporary home with the Slack poll on. config.json runs claude as /usr/bin/false, so a Slack call
/// that a guard lets through fails rather than reading a thread. The service never loads, so it starts no tmux server.
private func withSlackService(_ body: (Service) throws -> Void) throws {
  let home = Home(path: try makeShortTempFolder())
  defer { try? FileManager.default.removeItem(atPath: home.path) }
  let config: JSON = ["claude": "/usr/bin/false", "slack": ["pollSeconds": 1200]]
  try config.text.write(toFile: home.config, atomically: true, encoding: .utf8)
  try body(try Service(home: home, sbPath: "/usr/bin/true"))
}

extension Service {
  /// Adds a started session to the service and to the store, with the pause when one is given.
  fileprivate func addStarted(_ id: String, pause: Pause? = nil) throws {
    var s = Session(id: id, name: "t", cwd: "/tmp", branch: nil, claudeSessionId: "c-\(id)", model: nil, created: 0)
    s.started = true
    s.pause = pause
    try store.save(s)
    queue.sync { entries[id] = Entry(session: s) }
  }

  fileprivate func stored(_ id: String) -> Session? { queue.sync { entries[id]?.session } }
}

/// The text of the error that the body throws, or "no error".
private func refusal(_ body: () throws -> Void) -> String {
  do {
    try body()
    return "no error"
  } catch {
    return "\(error)"
  }
}

/// D8 and D2 of the pause-until-slack-reply plan, checked below `route`. Only `route` probes a Slack thread, and it
/// passes the probed thread on. So `setWait` and `pauseRequest` refuse a reply wait or a Slack pause condition
/// that reaches them any other way, and a met Slack condition never reaches `unpause`.
@Suite(.timeLimit(.minutes(1))) struct SlackConditionGuardTests {
  /// `armSessionWait` and `Service+Merge.swift` call `waitRequest` in-process with no probed thread.
  @Test func aReplyWaitWithoutAProbedThreadIsRefused() throws {
    try withSlackService { service in
      try service.addStarted("s1")
      let args: JSON = ["session": "s1", "kind": "reply", "target": .string(slackRoot), "by": "you"]

      let text = refusal { try service.queue.sync { _ = try service.waitRequest("wait", args, caller: .inProcess) } }

      #expect(text != "no error")
      #expect(!text.contains("slack.pollSeconds"), "\(text)")
      #expect(!text.contains("isn't a Slack message link"), "\(text)")
      #expect(service.stored("s1")?.waits?.isEmpty ?? true, "\(String(describing: service.stored("s1")?.waits))")
    }
  }

  @Test func aSlackPauseConditionWithoutAProbedThreadIsRefused() throws {
    try withSlackService { service in
      try service.addStarted("s1")
      let args: JSON = ["session": "s1", "until": .string(slackRoot), "reason": "waiting on Slack", "by": "you"]

      let text = refusal { try service.queue.sync { _ = try service.pauseRequest(args) } }

      #expect(text != "no error")
      #expect(!text.contains("isn't a PR"), "\(text)")
      #expect(!text.contains("slack.pollSeconds"), "\(text)")
      #expect(service.stored("s1")?.pause == nil)
    }
  }

  /// The probe of another thread doesn't let a reply wait or a Slack condition through.
  @Test func aProbeOfAnotherThreadIsRefused() throws {
    try withSlackService { service in
      try service.addStarted("s1")
      let wait: JSON = ["session": "s1", "kind": "reply", "target": .string(slackRoot), "by": "you"]
      let pause: JSON = ["session": "s1", "until": .string(slackRoot), "reason": "waiting on Slack", "by": "you"]

      let waitText = refusal {
        try service.queue.sync { _ = try service.waitRequest("wait", wait, caller: .inProcess, probed: otherThread) }
      }
      let pauseText = refusal { try service.queue.sync { _ = try service.pauseRequest(pause, probed: otherThread) } }

      #expect(waitText.contains("didn't check"), "\(waitText)")
      #expect(pauseText.contains("didn't check"), "\(pauseText)")
      #expect(service.stored("s1")?.waits?.isEmpty ?? true)
      #expect(service.stored("s1")?.pause == nil)
    }
  }

  /// D8 of the plan: an account with no usage left refuses the probe before any Slack call.
  @Test func theProbeRefusesAnAccountWithNoUsageLeft() throws {
    try withSlackService { service in
      try service.addStarted("s1")
      service.queue.sync { service.quota = NoBudget() }
      let request = Request(
        op: "wait", args: ["session": "s1", "kind": "reply", "target": .string(slackRoot), "by": "you"])

      let text = refusal { _ = try service.probeSlackThread(for: request, clientGone: { false }) }

      #expect(text.contains("has no usage left"), "\(text)")
    }
  }

  /// The refusal comes before the Slack call, which would fail with another error here.
  @Test(arguments: [true, false])
  func theProbeRefusesASlackPauseOnlyOnADoneSession(_ done: Bool) throws {
    try withSlackService { service in
      try service.addStarted("s1")
      service.queue.sync { service.entries["s1"]?.session.done = done }
      let request = Request(op: "pause", args: ["session": "s1", "until": .string(slackRoot), "by": "you"])

      let text = refusal { _ = try service.probeSlackThread(for: request, clientGone: { false }) }

      #expect(text.contains("is marked done") == done, "\(text)")
      #expect(text != "no error")
    }
  }

  /// A time condition resumes nothing on a done session and needs no Slack read, so `sb pause` still takes it.
  @Test func aTimedPauseOfADoneSessionStillWorks() throws {
    try withSlackService { service in
      try service.addStarted("s1")
      service.queue.sync { service.entries["s1"]?.session.done = true }

      let answer = service.handleOnLargeStack(
        Request(op: "pause", args: ["session": "s1", "until": "2h", "by": "you"]), origin: .mac)

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(service.stored("s1")?.pause != nil)
    }
  }

  /// Risk 2 of the plan: `resumeOnCondition` refuses a Slack condition, so a path that the plan missed fails closed
  /// and leaves the session paused.
  @Test func resumeOnConditionRefusesASlackCondition() throws {
    try withSlackService { service in
      let pause = Self.pausedOnSlack()
      let condition = try #require(pause.until)
      try service.addStarted("s1", pause: pause)
      // With the live cap full, a resume that got through would queue the start instead of launching claude.
      service.queue.sync { service.liveCap = 0 }

      let text = refusal {
        try service.queue.sync { _ = try service.resumeOnCondition("s1", condition, outcome: "Other replied") }
      }

      #expect(text != "no error")
      #expect(service.stored("s1")?.pause?.until?.id == "wb")
    }
  }

  private static let ask = SlackJudge.Ask(
    channel: "C0EXAMPLE01", thread: "1794965000.000100", after: "1794965000.000999", question: nil)
  private static let header = SlackPoll.Header(user: "U0OTHER", name: "Other", ts: "1794965100.000100")

  private static func pausedOnSlack() -> Pause {
    var condition = Wait(id: "wb", kind: .reply, created: 0)
    condition.url = slackRoot
    var pause = Pause(by: .you, since: 1)
    pause.until = condition
    return pause
  }

  /// A judge that started before the user paused again on the same thread must not answer the new pause.
  @Test func aJudgmentForAnEarlierConditionSetsNoAnswer() throws {
    try withSlackService { service in
      try service.addStarted("s1", pause: Self.pausedOnSlack())
      let judgment = SlackJudge.Judgment(answer: Self.header, newest: Self.header.ts, reason: "It answers.")

      service.queue.sync {
        service.applySlackJudgment(
          "s1", condition: "wa", candidate: Self.header, ask: Self.ask, .success(judgment))
      }

      #expect(service.stored("s1")?.pause?.answer == nil)
      #expect(service.stored("s1")?.pause?.until?.judged == nil)
    }
  }

  /// A judgment that memory forgot would start another judge on the same reply.
  @Test(arguments: [true, false])
  func aJudgmentThatTheStoreRefusesStaysInMemory(_ answers: Bool) throws {
    try withSlackService { service in
      try service.addStarted("s1", pause: Self.pausedOnSlack())
      try refuseSessionSaves(service.home)
      let judgment = SlackJudge.Judgment(
        answer: answers ? Self.header : nil, newest: Self.header.ts, reason: "The reason.")

      service.queue.sync {
        service.applySlackJudgment(
          "s1", condition: "wb", candidate: Self.header, ask: Self.ask, .success(judgment))
      }

      #expect(service.stored("s1")?.pause?.answer?.ts == (answers ? Self.header.ts : nil))
      #expect(service.stored("s1")?.pause?.until?.judged == Self.header.ts)
    }
  }

  /// A judge that finishes after the pause has an answer must not replace the answer that the user sees.
  @Test func aJudgmentAfterAnAnswerKeepsTheStoredAnswer() throws {
    try withSlackService { service in
      var pause = Self.pausedOnSlack()
      let kept = Pause.Answer(
        ts: "1794965100.000100", user: "U0OTHER", name: "Other", link: "https://example.slack.com/x", judged: true)
      pause.answer = kept
      try service.addStarted("s1", pause: pause)
      let later = SlackPoll.Header(user: "U0CAROL", name: "Carol", ts: "1794965200.000100")
      let judgment = SlackJudge.Judgment(answer: later, newest: later.ts, reason: "It answers.")

      service.queue.sync {
        service.applySlackJudgment("s1", condition: "wb", candidate: later, ask: Self.ask, .success(judgment))
      }

      #expect(service.stored("s1")?.pause?.answer == kept)
    }
  }
}
