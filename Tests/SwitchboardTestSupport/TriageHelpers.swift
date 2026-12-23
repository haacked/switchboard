@testable import SwitchboardCore

public func stop(_ id: Int64, _ t: Int64, _ reply: String) -> Event {
  Event(id: id, session: "s1", t: t, kind: "Stop", data: ["last_assistant_message": .string(reply)])
}

public func triageEvent(
  _ stop: Int64, title: String = "Pick a database", summary: String = "It asks which one.", options: [JSON] = [],
  seen: TriageSeen? = nil, kind: TriageKind = .decision
) -> Event {
  var data: [String: JSON] = [
    "stop": .number(Double(stop)), "title": .string(title), "kind": .string(kind.rawValue),
    "summary": .string(summary),
    "options": .array(options),
  ]
  if let seen { data["seen"] = try? JSON(encoding: seen) }
  return Event(id: stop + 1, session: "s1", t: 100, kind: "triage", data: .object(data))
}

public let postgres: JSON = [
  "label": "Postgres", "detail": "Already in use", "message": "Use Postgres.", "recommended": true,
]

public func item(_ f: SessionFacts, session s: Session = session(), now: Int64 = 1000) -> TriageItem? {
  Triage.item(f, Attention.evaluate(s, f, now: now), kind: s.kind)
}

public let proseQuestion = "I compared both.\n\nWhich database should I use, Postgres or SQLite?"
