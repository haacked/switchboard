@testable import SwitchboardCore

public let slackSendTool = "mcp__claude_ai_Slack__slack_send_message"

/// The `tool_response` of `slack_send_message`: an MCP content array whose one text block holds the result as
/// JSON text, as the Evidence sample in sb.db has it. A nil `channel` or `ts` leaves `message_context` out.
public func slackSendResponse(
  link: String, channel: String? = LinkFixtures.dmChannel, ts: String? = LinkFixtures.replyTs
)
  -> JSON
{
  var result: [String: JSON] = ["message_link": .string(link)]
  if let channel, let ts { result["message_context"] = ["message_ts": .string(ts), "channel_id": .string(channel)] }
  return [["type": "text", "text": .string(JSON.object(result).text)]]
}

/// A hook of the Slack connector's send tool, as sbd stores its payload.
public func slackSendHook(
  _ t: Int64, kind: String = "PostToolUse", tool: String = slackSendTool,
  input: [String: JSON] = ["channel_id": "U0EXAMPLE01", "message": "Hey, a heads-up about the flag cache"],
  response: JSON? = slackSendResponse(link: LinkFixtures.slackDM), agent: String? = nil
) -> Event {
  artifactHook(t, kind: kind, tool: tool, input: input, response: response, agent: agent)
}
