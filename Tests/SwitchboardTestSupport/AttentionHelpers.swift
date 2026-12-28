@testable import SwitchboardCore

public func session(done: Bool = false, wait: String? = nil) -> Session {
  var s = Session(id: "s1", name: "test", cwd: "/tmp", claudeSessionId: "uuid", created: 0)
  s.done = done
  if let wait { s.waits = [Wait(id: "w1", kind: .manual, note: wait, created: 0, then: .notify)] }
  return s
}

public func event(_ kind: String, _ t: Int64, _ fields: [String: JSON] = [:], id: Int64 = 0) -> Event {
  Event(id: id, session: "s1", t: t, kind: kind, data: .object(fields))
}

/// The prompt that UserPromptSubmit carried for a message from another
/// session on Claude Code 2.1.319.
public let peerMessage =
  "<cross-session-message from=\"uds:/tmp/cc-socks/86186.sock\" from-name=\"rebase-7\" from-mode=\"prompting\">\n"
  + "Rebase please.\n</cross-session-message>"

public func facts(_ events: [Event]) -> SessionFacts {
  var f = SessionFacts()
  for e in events { f.apply(e) }
  return f
}

public func tool(_ name: String, _ input: [String: JSON], id: String? = nil, agent: String? = nil) -> [String: JSON] {
  var fields: [String: JSON] = ["tool_name": .string(name), "tool_input": .object(input)]
  if let id { fields["tool_use_id"] = .string(id) }
  if let agent { fields["agent_id"] = .string(agent) }
  return fields
}
