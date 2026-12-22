import Foundation
import SwitchboardCore

extension Service {
  /// The `highlight` request, which highlights `session`, or with `highlighted` false clears its highlight. It
  /// records an event only when the value changes. It always returns the summary. It refuses a session that isn't a
  /// work session, a session whose evaluated state is Done, a session outside a scoped request's `scope`, and the
  /// asking session `caller`. A session that highlighted itself could raise its own priority.
  func highlightRequest(_ args: JSON) throws -> JSON {
    let on = args["highlighted"]?.bool ?? true
    let by = try Author(parsing: args["by"]?.string)
    let id = try lookupOther(args, refusing: on ? "highlight itself" : "change its own highlight")
    try requireInScope(.session(id), args)
    let e = entries[id]!
    if on {
      guard e.session.kind == .work else { throw APIError("only a work session can be highlighted") }
      if evaluate(e.session, e.facts, now: nowMs()).state == .done {
        throw APIError("\(e.session.name) is done")
      }
    }
    if (e.session.highlighted == true) != on {
      try update(id) { $0.highlighted = on ? true : nil }
      record(id, on ? "highlighted" : "unhighlighted", ["by": .string(by.rawValue)])
    }
    return try JSON(encoding: summary(id))
  }

  /// Clears the highlight of a session whose evaluated state is Done. When the store can't save the change, the
  /// flag stays set. The next verdict tries again.
  func clearHighlightOnDone(_ id: String, _ verdict: Verdict) {
    guard verdict.state == .done, entries[id]?.session.highlighted == true else { return }
    let cleared = logFailure("can't clear the highlight of \(id)") { try update(id) { $0.highlighted = nil } }
    guard cleared else { return }
    record(id, "unhighlighted", ["by": "sbd", "why": "done"])
  }
}
