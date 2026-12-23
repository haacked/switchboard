import Foundation

@testable import SwitchboardCore

/// A turn whose call opens a prompt for a tool whose dialog sbd can't tell apart.
public func fetchTurn() -> [Event] {
  let fetch = ["url": JSON.string("https://example.com")]
  return promptTurn(tool("WebFetch", fetch, id: "f1"), tool("WebFetch", fetch))
}

/// The data of a `send_pending` event for a message to alpha and bravo in Flags.
public func sendPendingData(text: String = "Rebase on main.") -> [String: JSON] {
  [
    "group": "gabc23", "groupName": "Flags", "text": .string(text),
    "targets": [["id": "s2", "name": "alpha"], ["id": "s3", "name": "bravo"]], "expires": 3_600_010,
  ]
}

/// A `send_pending` event 7, so its card's id is 7.
public func sendPending(text: String = "Rebase on main.") -> Event {
  Event(id: 7, session: "s1", t: 10, kind: "send_pending", data: .object(sendPendingData(text: text)))
}

public func sendDecided(_ card: Int64, _ decision: String, t: Int64 = 20) -> Event {
  event("send_decided", t, ["card": .number(Double(card)), "decision": .string(decision)])
}
