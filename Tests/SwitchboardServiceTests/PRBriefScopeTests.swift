import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// The brief comes from this Mac's GitHub login, so a host gets it only for a PR in a repo that its `repos` list.
@Suite struct PRBriefScopeTests {
  @Test(arguments: [("acme/widgets", true), ("acme/other", false)])
  func aHostReadsTheBriefOnlyOfARepoThatItMayRead(_ listed: String, _ shown: Bool) throws {
    let hosts: [String: JSON] = [
      "mini": [
        "kind": "ssh", "destination": .string(LinkBench.destination), "repos": .object([listed: "~/repo"]),
      ]
    ]
    let pr = PullRequest(
      id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", headSha: "abc")
    var session = Session(id: "m1", name: "m1", cwd: "/srv/repo", claudeSessionId: "u-m1", created: 5)
    session.host = "mini"
    session.started = true
    let events = [
      Event(session: "m1", t: 1, kind: "pr", data: ["pr": try JSON(encoding: pr), "comments": []]),
      Event(
        session: "m1", t: 2, kind: PRBrief.event,
        data: [
          "pr": 42, "head": "abc", "goal": "It fixes cohort order.", "touches": "Flags.", "breaks": [],
          "undo": "Revert it.", "unchecked": [], "diffRead": true,
        ]),
    ]
    try withHostService(hosts: hosts) { service, _ in
      service.queue.sync {
        service.entries["m1"] = Service.Entry(session: session)
        for event in events { service.entries["m1"]?.facts.apply(event) }
      }

      let (mac, host) = service.queue.sync {
        (service.summary("m1"), service.summary("m1", for: .remote(.host("mini"))))
      }

      #expect(mac.prBrief?.goal == "It fixes cohort order.")
      #expect((host.prBrief != nil) == shown)
    }
  }
}

extension PRBriefScopeTests {
  /// The session's PR is in a repo that the host may read. The older brief is about a PR in another repo.
  @Test(arguments: [("acme/widgets", true), ("acme/other", false)])
  func aHostReadsTheEventOnlyOfABriefOfARepoThatItMayRead(_ briefed: String, _ shown: Bool) throws {
    let hosts: [String: JSON] = [
      "mini": ["kind": "ssh", "destination": .string(LinkBench.destination), "repos": ["acme/widgets": "~/repo"]]
    ]
    var session = Session(id: "m1", name: "m1", cwd: "/srv/repo", claudeSessionId: "u-m1", created: 5)
    session.host = "mini"
    let pr = PullRequest(
      id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", headSha: "abc")
    let brief = Event(
      session: "m1", t: 2, kind: PRBrief.event,
      data: ["repo": .string(briefed), "pr": 7, "head": "abc", "goal": "It fixes cohort order."])
    try withHostService(hosts: hosts) { service, _ in
      let read = try service.queue.sync {
        service.entries["m1"] = Service.Entry(session: session)
        service.entries["m1"]?.facts.apply(Event(session: "m1", t: 1, kind: "pr", data: ["pr": try JSON(encoding: pr)]))
        return service.event(brief, shownTo: .host("mini"))
      }

      #expect((read.data["goal"] != nil) == shown)
    }
  }
}
