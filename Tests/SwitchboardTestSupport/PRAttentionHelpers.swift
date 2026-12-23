@testable import SwitchboardCore

public func prEvent(_ t: Int64, _ pr: PullRequest?, comments: [PRComment] = []) throws -> Event {
  event("pr", t, ["pr": try pr.map { try JSON(encoding: $0) } ?? .null, "comments": try JSON(encoding: comments)])
}

public func worktreeEvent(_ t: Int64, dirty: Int) -> Event {
  event("worktree", t, ["dirty": .number(Double(dirty))])
}

public func goneEvent(_ t: Int64) -> Event {
  event("worktree", t, ["dirty": .null, "gone": true])
}

public func trunkComment(_ id: String = "IC_trunk") -> PRComment {
  PRComment(id: id, author: "trunk-io[bot]", createdAt: "2026-10-25T00:00:00Z", body: "<!-- Trunk Merge -->")
}

/// The facts of a session whose turn ended with `reply`, then got its PR.
/// `then` holds the events that arrive after the PR, such as a prompt that starts a turn.
public func prFacts(
  _ pr: PullRequest?, comments: [PRComment] = [], dirty: Int? = nil, gone: Bool = false, reply: String = "Pushed.",
  then: [Event] = []
) throws -> SessionFacts {
  var events = [
    event("UserPromptSubmit", 0, ["prompt": "go"]), event("Stop", 1, ["last_assistant_message": .string(reply)]),
    try prEvent(2, pr, comments: comments),
  ]
  if let dirty { events.append(worktreeEvent(3, dirty: dirty)) }
  if gone { events.append(goneEvent(3)) }
  return facts(events + then)
}
