import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// Another session's PR that GitHub says needs a review and conflicts with master.
private func blockedPR() -> PullRequest {
  var pr = PullRequest(
    id: "PR_144914", number: 144914, url: "https://github.com/PostHog/posthog/pull/144914", repo: "PostHog/posthog",
    head: "cohort-access", headSha: "abc123", reviewDecision: .reviewRequired, checks: "SUCCESS",
    reviewRequests: ["team-feature-flags"], trunkConfig: false, reviewDecisionRead: true, mergeQueue: false)
  pr.base = "master"
  pr.mergeable = .conflicting
  return pr
}

/// The event at `t`, whose id is `t` too, because a `triage` event names its Stop by id.
private func logged(_ session: String, _ kind: String, _ t: Int64, _ fields: [String: JSON] = [:]) -> Event {
  Event(id: t, session: session, t: t, kind: kind, data: .object(fields))
}

extension Service {
  fileprivate func apply(_ events: [Event]) {
    queue.sync { for e in events { entries[e.session]!.facts.apply(e) } }
  }

  /// s1's reply passes on a claim that #144914 is ready, and its summary offers to enqueue it. s2 owns #144914.
  fileprivate func relayClaim() throws {
    try addLive("s1", name: "relay")
    try addLive("s2", name: "cohort-access")
    let summary = TriageSummary(
      title: "Enqueue #144914?", kind: .approval, summary: "The cohort session says #144914 is approved.",
      options: [TriageOption(label: "Enqueue", message: "Yes, enqueue PostHog/posthog#144914.", recommended: true)])
    var data = try #require(try JSON(encoding: summary).object)
    let t = Int64(Date().timeIntervalSince1970 * 1000)
    data["stop"] = .number(Double(t + 1))
    apply([
      logged("s1", "UserPromptSubmit", t, ["prompt": "go"]),
      logged("s1", "Stop", t + 1, ["last_assistant_message": "#144914 is approved and ready. Want me to enqueue it?"]),
      logged("s1", "triage", t + 2, data),
      logged("s2", "pr", t + 3, ["pr": try JSON(encoding: blockedPR()), "comments": []]),
    ])
  }
}

@Suite struct PRCrossCheckServiceTests {
  @Test func anOptionThatEnqueuesAnotherSessionsBlockedPRShowsItsStateAndIsNotTheMainOption() throws {
    try withService { service, _ in
      try service.relayClaim()

      let item = try service.queue.sync { try #require(service.summary("s1").triage) }

      try #require(item.source == .summary)
      let callout = try #require(item.callouts.first { $0.title.contains("#144914") })
      // s1 has no repo of its own, so the title names the PR's repo.
      #expect(callout.title == "PostHog/posthog#144914: review required, conflicts with master")
      #expect(callout.kind == .warning)
      #expect(callout.body.contains("cohort-access"))
      #expect(item.options.first?.recommended == false)
      #expect(item.options.first?.caution == callout.title)
      #expect(item.primary == nil)
    }
  }

  @Test func aRequestThatMayNotReadTheOwnersGitHubDataGetsNoCallout() throws {
    try withService { service, _ in
      try service.relayClaim()

      let item = try service.queue.sync { try #require(service.summary("s1", for: .remote(.host("mini"))).triage) }

      #expect(!item.callouts.contains { $0.title.contains("#144914") })
      #expect(item.options.first?.caution == nil)
    }
  }
}
