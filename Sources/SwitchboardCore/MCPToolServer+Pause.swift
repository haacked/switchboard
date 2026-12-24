import Foundation

extension MCPToolServer {
  static let pauseTools: [Tool] = [
    Tool(
      "pause",
      "Pauses one session, or each session in a project that has started, isn't done, and isn't paused. A pause stops claude after its current tool call finishes, or once its turn ends for a session on a host or for Codex, and keeps it stopped. No new tool call starts in between. Switchboard holds every message, notice, and wait outcome for the session until it resumes, and nothing else starts it. Give exactly one of `session` and `project`. `until` resumes the session on its own: at a time such as 2h or 2026-11-15 09:00, when a PR such as #123 or owner/name#123 merges, or when another session reaches a state, written session:<name>[=<state>] (Done by default). A Slack thread link as `until` never resumes the session. Switchboard checks at once that it can read the thread. When someone other than the user or a bot answers the question in the thread, Switchboard moves the session to Needs you with a link to the answer. A reply that only acknowledges the question does not count. `remind_after` moves the session to Needs you after a duration or at a time, as a reminder. It works alone or with any `until`, and with a time `until` it must come first. In both cases the session stays paused and its messages stay held until `resume`. A session can pause itself, such as when the user asks you to pause: pass your own id, the value of SB_SESSION_ID, as `session`. That pause starts when your turn ends, so end your turn after this call and don't poll for it. `resume` on your own session before then cancels it. To wait for CI, a review, or a reply and still get messages, use `set_wait` instead. To free CPU or to hold work, pause a session instead of stopping it, because a stopped session moves to Needs you and wakes on the next message.",
      [
        "session": session, "project": project,
        "until": string(
          "When the session resumes on its own: a duration or time such as 2h or 2026-11-15 09:00, a PR that merges, such as #123, owner/name#123, or a PR URL; or session:<name>[=<state>]. A Slack thread link instead moves the session to Needs you when someone answers the question in the thread, and the session stays paused. Omit it to stay paused until `resume`."
        ),
        "reason": string(
          "Why the session is paused, in one line. Switchboard shows it to the user on the session's Paused line."),
        "message": string(
          "The message that the session gets when it resumes, before the messages that were held. Default: a note that it was paused."
        ),
        "remind_after": string(
          "When the user gets a reminder about the paused session: a duration or time such as 5d or 2026-11-15 09:00. The session moves to Needs you and stays paused. It is for one session only: a pause with both `project` and `remind_after` fails."
        ),
      ]),
    Tool(
      "resume",
      "Resumes a paused session, or each paused session in a project. Give exactly one of `session` and `project`. The session first gets `message`, else the message stored with its pause, else a note that it was paused. Then it gets the messages that were held. On a session that asked for a pause or its own removal at the end of its turn, it cancels that instead, and the session gets a message only when you give `message`.",
      ["session": session, "project": project, "message": string("The message that each session resumes with.")]),
  ]

  func pause(_ args: JSON, _ scoped: Scoped?) throws -> JSON {
    var request = try pauseTarget(args, scoped).merging(pick(args, ["until", "reason", "message"])) { $1 }
    request["remindAfter"] = args["remind_after"]
    return try client.call("pause", request, timeout: SlackPoll.setTimeout(op: "pause", args: request))
  }

  func resume(_ args: JSON, _ scoped: Scoped?) throws -> JSON {
    // A resume can check out a whole repo when the session's worktree is gone.
    try client.call("resume", pauseTarget(args, scoped).merging(pick(args, ["message"])) { $1 }, timeout: 300)
  }

  /// The request's target, exactly one of `session` and `group`, and who asks. A scoped server also sends its
  /// group as `scope` and its session as `caller`, so that sbd checks the target in the same step as the change.
  private func pauseTarget(_ args: JSON, _ scoped: Scoped?) throws -> [String: JSON] {
    var request: [String: JSON] = ["by": MCPToolServer.byClaude]
    switch (args["session"]?.string, args["group"]?.string) {
    case (.some, nil): request["session"] = try sessionID(args, scoped)
    case (nil, .some(let ref)) where !ref.isEmpty: request["group"] = try groupID(args, scoped)
    default: throw APIError("name exactly one of session and project")
    }
    if let caller {
      request["from"] = .string(caller)
      if scoped != nil { request["caller"] = .string(caller) }
    }
    if let scoped { request["scope"] = .string(scoped.group.id) }
    return request
  }
}
