import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private func waitingOnAQuestion(acknowledged: Bool = false) -> SessionSummary {
  var s = SessionSummary(
    id: "s1", name: "widgets", cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: "c-s1", state: .waiting,
    reason: "", since: 0, lastActivity: 0, live: false, claudePid: nil, attached: false,
    lastReply: "I compared both.\n\nWhich database should I use?", waits: [], notes: [])
  if acknowledged { s.acknowledged = true }
  return s
}

@Suite struct InboxAuditServiceTests {
  @Test func eachNewFindingSavesItsSummaryOnce() throws {
    let h = try PollerHarness()
    func saved() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: h.home.audit)) ?? []).sorted() }

    h.service.runAudit([waitingOnAQuestion()], now: 1)
    h.service.runAudit([waitingOnAQuestion()], now: 2)
    #expect(saved() == ["s1-unanswered-question-1.json"])

    h.service.runAudit([waitingOnAQuestion(acknowledged: true)], now: 3)
    h.service.runAudit([waitingOnAQuestion()], now: 4)
    #expect(saved() == ["s1-unanswered-question-1.json", "s1-unanswered-question-4.json"])

    let json = try #require(JSON.parse(try String(contentsOfFile: "\(h.home.audit)/s1-unanswered-question-1.json")))
    #expect(json["finding"]?["check"]?.string == "unanswered-question")
    #expect(json["summary"]?["id"]?.string == "s1")
  }

  /// A Depot change records a `pr` event without a GitHub read, so the event must not hide a late GitHub read.
  @Test func theLateReadIsThePollersReadEvenAfterANewerPREvent() throws {
    let h = try PollerHarness(pollSeconds: 30)
    try h.service.addLive("s1", name: "s1")
    let now = nowMs()
    let pr = cachePR()
    h.service.queue.sync {
      h.service.entries["s1"]!.facts.apply(
        Event(session: "s1", t: now, kind: "pr", data: ["pr": (try? JSON(encoding: pr)) ?? .null, "comments": []]))
    }
    let read = now - 3_600_000
    h.poller.polledAt.withLock { $0[pr.id] = GitHubPoller.PolledPR(at: read, needs: []) }

    #expect(h.service.queue.sync { h.service.summary("s1").pr?.lateRead } == read)
  }

  /// The PR only awaits a review, and sbd read it 100 s ago. It polls every 30 s for 15 minutes after a new wait, and
  /// every 2 minutes otherwise.
  @Test(arguments: [(nil, false), (60_000, true), (16 * 60_000, false)] as [(Int64?, Bool)])
  func theLateReadCountsTheIntervalThatThePRPollsAt(_ waitedAgo: Int64?, _ late: Bool) throws {
    let h = try PollerHarness(pollSeconds: 30)
    try h.service.addLive("s1", name: "s1")
    let now = nowMs()
    let pr = cachePR()
    try #require(GitHub.onlyAwaitsReview(pr, needs: [.reviews]))
    h.service.queue.sync {
      h.service.entries["s1"]!.facts.apply(
        Event(session: "s1", t: now, kind: "pr", data: ["pr": (try? JSON(encoding: pr)) ?? .null, "comments": []]))
    }
    let read = now - 100_000
    h.poller.polledAt.withLock {
      $0[pr.id] = GitHubPoller.PolledPR(at: read, needs: [.reviews], changedAt: waitedAgo.map { now - $0 })
    }

    #expect(h.service.queue.sync { h.service.summary("s1").pr?.lateRead } == (late ? read : nil))
  }

  /// After a restart, each 30 s poll tries again to read a PR that no poll has read yet.
  @Test func aPRThatNoPollHasReadIsLateAfterThreePollIntervals() throws {
    let h = try PollerHarness(pollSeconds: 30)
    try h.service.addLive("s1", name: "s1")
    let read = nowMs() - 100_000
    let pr = cachePR()
    h.service.queue.sync {
      h.service.entries["s1"]!.facts.apply(
        Event(session: "s1", t: read, kind: "pr", data: ["pr": (try? JSON(encoding: pr)) ?? .null, "comments": []]))
    }

    #expect(h.service.queue.sync { h.service.summary("s1").pr?.lateRead } == read)
  }

  @Test(arguments: [false, true])
  func theReplyOpSaysWhetherATurnIsRunning(_ running: Bool) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      service.queue.sync {
        service.entries["s1"]!.facts.apply(
          Event(session: "s1", t: 1, kind: "Stop", data: ["last_assistant_message": "Done."]))
        if running {
          service.entries["s1"]!.facts.apply(
            Event(session: "s1", t: 2, kind: "UserPromptSubmit", data: ["prompt": "Run the tests."]))
        }
      }

      let response = service.handleOnLargeStack(Request(op: "reply", args: ["session": "s1"]))

      #expect(response.ok, "\(response.error ?? "")")
      #expect(response.result?["turnRunning"]?.bool == running)
    }
  }

  @Test func aCardRecordsThePRLineAndTheStateThatTheSessionSaw() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let pr = PullRequest(
        id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets",
        headSha: "abc", checks: "PENDING")
      service.queue.sync {
        service.entries["s1"]!.facts.apply(
          Event(session: "s1", t: 1, kind: "pr", data: ["pr": (try? JSON(encoding: pr)) ?? .null, "comments": []]))
      }

      let response = service.handleOnLargeStack(
        Request(op: "summary-set", args: ["session": "s1", "card": ["summary": "It pushed the fix."]]))

      #expect(response.ok, "\(response.error ?? "")")
      let seen = service.queue.sync { service.entries["s1"]?.facts.sessionSummary?.value.seen }
      #expect(seen?.pr == PRSummary(pr).line)
      #expect(seen?.state == service.queue.sync { service.summary("s1").state })
    }
  }
}
