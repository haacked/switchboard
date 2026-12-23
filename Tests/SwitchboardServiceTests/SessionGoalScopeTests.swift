import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let goal = "Logging in returns people to the page they left."

/// A host reads a session's goal only where it may read the brief of the session's PR: when its `repos` list the
/// session's repo. That repo is the PR's, or the one that the origin remote names when the session has no PR.
@Suite struct SessionGoalScopeTests {
  /// Runs `body` with a session on mini that has a goal and whose origin is acme/widgets. mini lists only `listed`.
  private func withGoal(
    listed: String, pr: PullRequest? = nil,
    answer: Result<SessionNamer.Answer, any Error> = .success(
      SessionNamer.Answer(name: "fix-login-redirect", goal: goal)), _ body: (Service) throws -> Void
  ) throws {
    let hosts: [String: JSON] = [
      "mini": ["kind": "ssh", "destination": .string(LinkBench.destination), "repos": .object([listed: "~/repo"])]
    ]
    try withHostService(hosts: hosts) { service, _ in
      var session = Session(id: "m1", name: "repo", cwd: "/srv/repo", claudeSessionId: "u-m1", created: 5)
      session.host = "mini"
      session.started = true
      try service.store.save(session)
      service.queue.sync {
        service.entries["m1"] = Service.Entry(session: session)
        let folder = SitePath(session.cwd, at: service.site(for: session))
        service.checkouts[folder] = (session.cwd, nowMs(), false)
        service.repositories[folder] = Service.CheckoutOrigin(
          github: "acme/widgets", gitlab: nil, readMs: nowMs(), failed: false)
        service.entries["m1"]?.facts.pr = pr
        service.entries["m1"]?.pendingName = session.name
        service.finishSessionName("m1", HeadlessOutcome(reply: nil, result: answer))
      }
      try body(service)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [("acme/widgets", true), ("acme/other", false)])
  func aHostReadsTheGoalOnlyOfASessionInARepoThatItMayRead(_ listed: String, _ shown: Bool) throws {
    try withGoal(listed: listed) { service in
      let (mac, host) = service.queue.sync {
        (service.summary("m1"), service.summary("m1", for: .remote(.host("mini"))))
      }

      #expect(mac.goal == goal)
      #expect(host.goal == (shown ? goal : nil))
      #expect(host.name == "fix-login-redirect")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHostThatMayReadOnlyTheOriginReadsNoGoalOfASessionWithAPRInAnotherRepo() throws {
    let pr = PullRequest(
      id: "PR_42", number: 42, url: "https://github.com/acme/other/pull/42", repo: "acme/other", headSha: "abc")
    try withGoal(listed: "acme/widgets", pr: pr) { service in
      let (host, read) = try service.queue.sync {
        let event = try #require(try service.store.events(session: "m1", kinds: [SessionNamer.event]).last)
        return (service.summary("m1", for: .remote(.host("mini"))), service.event(event, shownTo: .host("mini")))
      }

      #expect(host.goal == nil)
      #expect(host.name == "fix-login-redirect")
      #expect(read.data["goal"] == nil)
      #expect(read.data["name"] == "fix-login-redirect")
    }
  }

  /// `sb events` on the host reads the stored events, which can hold the goal too.
  @Test(.timeLimit(.minutes(1)), arguments: [("acme/widgets", true), ("acme/other", false)])
  func aHostReadsTheGoalInEventsOnlyOfASessionInARepoThatItMayRead(_ listed: String, _ shown: Bool) throws {
    try withGoal(listed: listed) { service in
      let (stored, read) = try service.queue.sync {
        let events = try service.store.events(session: "m1", limit: 1_000)
        return (events, events.map { service.event($0, shownTo: .host("mini")) })
      }

      #expect(stored.contains { $0.data.text.contains(goal) })
      #expect(read.contains { $0.data.text.contains(goal) } == shown)
    }
  }

  /// The error of a failed call can quote claude's output, which can hold the goal.
  @Test(.timeLimit(.minutes(1)), arguments: [("acme/widgets", true), ("acme/other", false)])
  func aHostReadsTheErrorOfAFailedCallOnlyOfASessionInARepoThatItMayRead(_ listed: String, _ shown: Bool) throws {
    try withGoal(listed: listed, answer: .failure(APIError("claude failed: \(goal)"))) { service in
      let (stored, read) = try service.queue.sync {
        let event = try #require(try service.store.events(session: "m1", kinds: [SessionNamer.event]).last)
        return (event, service.event(event, shownTo: .host("mini")))
      }

      #expect(stored.data.text.contains(goal))
      #expect(read.data.text.contains(goal) == shown)
    }
  }
}
