@testable import SwitchboardCore

/// The data of an `mcp_request` event. A nil `servers` is the full setup, which sbd records as an explicit null.
public func mcpRequestData(_ servers: [String]? = ["grafana"], reason: String = "Read the deploy dashboards.")
  -> [String: JSON]
{
  ["servers": servers.map { .array($0.map(JSON.string)) } ?? .null, "reason": .string(reason)]
}

/// An `mcp_request` event 9, so its card's id is 9.
public func mcpRequestEvent(
  _ servers: [String]? = ["grafana"], reason: String = "Read the deploy dashboards.", id: Int64 = 9, t: Int64 = 10
) -> Event {
  Event(id: id, session: "s1", t: t, kind: "mcp_request", data: .object(mcpRequestData(servers, reason: reason)))
}

/// The `mcp_decided` event that closes card `card`. `servers` is the conversation's list after the decision.
public func mcpDecidedEvent(_ card: Int64, _ decision: String, servers: [String]? = [], t: Int64 = 20) -> Event {
  event(
    "mcp_decided", t,
    [
      "card": .number(Double(card)), "decision": .string(decision),
      "servers": servers.map { .array($0.map(JSON.string)) } ?? .null,
    ])
}

/// The card that an `mcp_request` event opens.
public func mcpCard(_ servers: [String]? = ["grafana"], reason: String = "Read the deploy dashboards.") -> Card {
  facts([mcpRequestEvent(servers, reason: reason)]).cards[0]
}
