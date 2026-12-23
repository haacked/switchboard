@testable import SwitchboardCore

/// The short link that a publish's `tool_response.url` holds.
public let artifactShortId = "AbCdEfGhIjKlMnOpQrStUv"
public let artifactShortURL = "https://claude.ai/artifact/\(artifactShortId)"

/// The `artifact_id` of the same artifact. A `/code/artifact/<uuid>` link names it.
public let artifactUUID = "00000000-1111-2222-3333-444444444444"
public let artifactCodeURL = "https://claude.ai/code/artifact/\(artifactUUID)"

/// A hook of Claude Code's Artifact tool, as sbd stores its payload. A nil `response` leaves `tool_response` out.
public func artifactHook(
  _ t: Int64, kind: String = "PostToolUse", tool: String = "Artifact", input: [String: JSON], response: JSON?,
  agent: String? = nil
) -> Event {
  var fields: [String: JSON] = [
    "hook_event_name": .string(kind), "session_id": "uuid", "tool_name": .string(tool),
    "tool_use_id": .string("toolu_\(t)"), "tool_input": .object(input), "permission_mode": "default",
    "cwd": "/tmp", "transcript_path": "/tmp/t.jsonl", "duration_ms": 812,
  ]
  if let response { fields["tool_response"] = response }
  if let agent { fields["agent_id"] = .string(agent) }
  return event(kind, t, fields)
}
