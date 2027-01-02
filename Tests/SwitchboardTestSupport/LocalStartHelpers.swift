import SwitchboardCore

// The events of a host session's request to start a session on this Mac, as the JSON that sbd records. No type of the
// feature appears here, so these also show what an older or a changed type reads.

/// What the host asked for, with every optional field.
public func localStartRequestData(
  repository: String = "acme/widgets", branch: String = "robin/fix-login", prompt: String = "Fix the login page.",
  name: String = "fix login"
) -> [String: JSON] {
  [
    "repository": .string(repository), "branch": .string(branch), "base": "origin/release", "prompt": .string(prompt),
    "name": .string(name), "model": "opus", "mode": "plan",
  ]
}

/// What sbd resolved on this Mac. No value of `localStartMacMarks` may reach a host.
public let localStartMacData: [String: JSON] = [
  "checkout": "/Users/robin/zq-checkout/widgets", "worktree": "/Users/robin/zq-trees/widgets/robin/fix-login",
  "baseRef": "origin/release", "baseCommit": "c0ffee1234c0ffee1234c0ffee1234c0ffee1234", "baseIsMerged": true,
  "account": "/Users/robin/.zq-account", "model": "opus", "mode": "plan", "claudeArgs": ["--zq-claude-arg"],
  "requestId": "5a5a5a5a-1111-4222-8333-444455556666",
]

/// What an approval can add to the `local_start_decided` event for the Mac, and a field that no reader knows.
public let localStartOutcomeData: [String: JSON] = [
  "session": "swb_zqchild", "sessionName": "zq child name", "error": "fatal: zq raw error", "later": "zq later field",
]

/// Each value that only this Mac may read, in the proposal and in the decision.
public let localStartMacMarks = [
  "zq-checkout", "zq-trees", "c0ffee1234", ".zq-account", "--zq-claude-arg", "5a5a5a5a-1111",
]
public let localStartOutcomeMarks = ["swb_zqchild", "zq child name", "zq raw error", "zq later field"]

/// The data of a `local_start_proposed` event. A nil `mac` is the copy that a host reads.
public func localStartData(
  request: [String: JSON] = localStartRequestData(), callerName: String = "box work", host: String = "mini",
  mac: [String: JSON]? = localStartMacData, expires: Int64 = 86_400_010
) -> [String: JSON] {
  var data: [String: JSON] = [
    "request": .object(request), "callerName": .string(callerName), "host": .string(host),
    "expires": .number(Double(expires)),
  ]
  if let mac { data["mac"] = .object(mac) }
  return data
}

/// A `local_start_proposed` event 21 on the calling session s1, so its card's id is 21.
public func localStartProposed(_ data: [String: JSON] = localStartData(), id: Int64 = 21, t: Int64 = 10) -> Event {
  Event(id: id, session: "s1", t: t, kind: "local_start_proposed", data: .object(data))
}

public func localStartClaimed(_ card: Int64 = 21, t: Int64 = 15) -> Event {
  event("local_start_claimed", t, ["card": .number(Double(card))])
}

public func localStartDecided(_ card: Int64 = 21, _ decision: String, t: Int64 = 20) -> Event {
  event("local_start_decided", t, ["card": .number(Double(card)), "decision": .string(decision)])
}

/// The event kinds that only sbd records for these cards.
public let localStartKinds = ["local_start_proposed", "local_start_claimed", "local_start_decided"]

/// Every decision that closes a card.
public let localStartDecisions = ["approved", "denied", "expired", "failed"]
