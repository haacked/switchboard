import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let head = "abc123"
private let offer = "Pushed.\n\nWant me to push the tag too?"
private let conflictReason = "merge main in; #42 conflicts with main"

private func conflictingPR() -> PullRequest {
  PullRequest(
    id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", head: "feature",
    headSha: head, mergeable: .conflicting)
}

private func factsEvent(_ kind: String, _ t: Int64, _ fields: [String: JSON] = [:]) -> Event {
  Event(session: "s1", t: t, kind: kind, data: .object(fields))
}

extension Service {
  /// A session whose turn ended with an offer, after which the poller read a conflict on its PR.
  fileprivate func addOfferBesideAConflict(_ id: String) throws {
    try addLive(id, name: id)
    let events = [
      factsEvent("UserPromptSubmit", 1, ["prompt": "go"]),
      Event(id: 2, session: id, t: 2, kind: "Stop", data: ["last_assistant_message": .string(offer)]),
      factsEvent("pr", 3, ["pr": try JSON(encoding: conflictingPR()), "comments": []]),
    ]
    queue.sync { for e in events { entries[id]!.facts.apply(e) } }
  }

  fileprivate func turnItem(_ id: String) throws -> TriageItem {
    try queue.sync { try #require(summary(id).triage) }
  }

  fileprivate func request(_ id: String, ref: String, message: String) -> InboxRequest? {
    queue.sync { inboxRequest(id, ref: ref, message: message) }
  }
}

/// `inboxRequest` on an item that leads with the session's ask and carries a rule's button beside it.
@Suite struct InboxRequestBesideReplyTests {
  @Test func theRulesButtonRecordsTheRulesRequest() throws {
    try withService { service, _ in
      try service.addOfferBesideAConflict("s1")
      let item = try service.turnItem("s1")
      try #require(item.source == .fallback, "\(item.source)")
      let merge = try #require(item.options.first { $0.label == "Merge main" }, "\(item.options.map(\.label))")

      let request = try #require(service.request("s1", ref: item.ref, message: merge.message ?? ""))

      #expect(request.state == .needsYou)
      #expect(request.reason == conflictReason)
      #expect(request.head == head)
      #expect(request.message == merge.message)
    }
  }

  @Test(arguments: ["Yes", "No"])
  func anAnswerToTheAskRecordsNoRequest(_ answer: String) throws {
    try withService { service, _ in
      try service.addOfferBesideAConflict("s1")
      let item = try service.turnItem("s1")
      try #require(item.options.contains { $0.message == answer }, "\(item.options.map(\.label))")

      #expect(service.request("s1", ref: item.ref, message: answer) == nil)
    }
  }

  @Test func aMessageThatNoRuleOffersRecordsNoRequest() throws {
    try withService { service, _ in
      try service.addOfferBesideAConflict("s1")
      let item = try service.turnItem("s1")

      #expect(service.request("s1", ref: item.ref, message: "Rebase it on main instead.") == nil)
    }
  }

  @Test func aRefThatIsNotTheItemsRecordsNoRequest() throws {
    try withService { service, _ in
      try service.addOfferBesideAConflict("s1")
      let item = try service.turnItem("s1")
      let merge = try #require(item.options.first { $0.label == "Merge main" })

      #expect(service.request("s1", ref: "stop:1", message: merge.message ?? "") == nil)
    }
  }
}
