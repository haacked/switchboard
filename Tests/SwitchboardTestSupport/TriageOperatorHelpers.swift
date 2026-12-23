@testable import SwitchboardCore

/// A `report` event that the `operator-report` request records.
public func opReport(_ id: Int64, _ text: String, needsYou: Bool = true, about: String? = nil, t: Int64? = nil) -> Event
{
  var data: [String: JSON] = ["text": .string(text), "needsYou": .bool(needsYou)]
  if let about { data["about"] = .string(about) }
  return Event(id: id, session: "s1", t: t ?? id, kind: "report", data: .object(data))
}

public func kindSession(_ kind: SessionKind, waits: [Wait] = [], done: Bool = false) -> Session {
  let name = kind == .operator ? Manager.operatorName : "s1"
  var s = Session(id: "s1", name: name, cwd: "/tmp", claudeSessionId: "uuid", created: 0)
  switch kind {
  case .work: break
  case .manager: s.manager = true
  case .chat: s.chat = "g1"
  case .operator:
    s.manager = true
    s.isOperator = true
  case .operatorChat:
    s.manager = true
    s.operatorChat = true
  }
  s.done = done
  if !waits.isEmpty { s.waits = waits }
  return s
}

public func operatorSession(waits: [Wait] = [], done: Bool = false) -> Session {
  kindSession(.operator, waits: waits, done: done)
}
