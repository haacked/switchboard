import Foundation

@testable import SwitchboardCore

/// Three decisions with every field written out, as a cleaned card stores
/// them: one with a recommended option, one without a recommendation, and
/// one multi-select decision.
public let threeDecisions: JSON = [
  [
    "number": 1, "header": "Database", "question": "Which database should sbd use?",
    "context": "Postgres is already in use.", "multiSelect": false,
    "options": [
      ["label": "Postgres", "detail": "Already in use", "recommended": true],
      ["label": "SQLite", "recommended": false],
    ],
  ],
  [
    "number": 2, "header": "Name", "question": "What should the new note be called?", "multiSelect": false,
    "options": [["label": "to-do", "recommended": false], ["label": "follow-up note", "recommended": false]],
  ],
  [
    "number": 3, "header": "Icons", "question": "Which tiles show the icon?", "multiSelect": true,
    "options": [
      ["label": "Plain notes", "recommended": false], ["label": "Follow-ups", "recommended": false],
      ["label": "Groups", "recommended": false],
    ],
  ],
]

/// A summary of a turn whose reply asks for the three decisions.
public let decisionSummaryJSON: JSON = [
  "title": "Answer three design choices", "kind": "decision",
  "summary": "It planned the storage.\nIt needs three decisions.", "options": [], "callouts": [],
  "decisions": threeDecisions,
]

/// The `decisions_opened` event that the first answer records.
public func decisionsOpened(_ id: Int64, t: Int64 = 200, ref: String, decisions: JSON = threeDecisions) -> Event {
  Event(id: id, session: "s1", t: t, kind: "decisions_opened", data: ["decisions": decisions, "ref": .string(ref)])
}
