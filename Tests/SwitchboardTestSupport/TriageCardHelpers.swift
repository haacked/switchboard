@testable import SwitchboardCore

/// The `summary` event that `sb summary set` records with the cleaned card.
public func summaryEvent(_ id: Int64, _ t: Int64, _ summary: TriageSummary) throws -> Event {
  Event(id: id, session: "s1", t: t, kind: "summary", data: try JSON(encoding: summary))
}

public let sessionCard = TriageSummary(
  title: "Pick how to land #42", kind: .decision, summary: "Opened #42.\nIt needs a call.",
  options: [
    TriageOption(label: "Fix it", action: .send, message: "Fix it.", recommended: true),
    TriageOption(label: "Skip", action: .done),
  ],
  callouts: [Callout(kind: .decision, title: "Kept the old API", body: "Callers still use it.")])

/// `item(_:)` under a name that a local `item` doesn't shadow inside `#require`.
public func itemOf(_ f: SessionFacts) -> TriageItem? { item(f) }

public func cleaned(_ raw: JSON, now: Int64 = 1_000) throws -> TriageCard.Cleaned {
  try TriageCard.clean(raw, now: now)
}
