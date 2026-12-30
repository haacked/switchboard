import Foundation
import SwitchboardCore

extension Service {
  /// How often sbd runs `InboxAudit` over every session.
  static let auditEveryMs: Int64 = 60_000

  /// Runs the audit when `auditEveryMs` passed since the last one. The first tick only starts the count, so the
  /// first audit reads PRs that the poller read since sbd started.
  func auditIfDue(now: Int64) {
    guard !loading else { return }
    guard let last = audited else {
      audited = now
      return
    }
    guard now - last >= Self.auditEveryMs else { return }
    audited = now
    // `summary` takes about 190 KB of stack in a debug build, and the tick's thread has 512 KB. A state-queue
    // thread runs the block with nothing else on its stack.
    work.async(on: queue) { [self] in runAudit(summaries(), now: now) }
  }

  /// Logs each finding in `sessions` that the last audit didn't log, with the session's summary saved as JSON under
  /// `Home.audit`. A finding that goes away and comes back is logged again.
  func runAudit(_ sessions: [SessionSummary], now: Int64) {
    var found: Set<String> = []
    for s in sessions where s.state != .notStarted {
      for finding in InboxAudit.check(s) {
        let key = "\(s.id) \(finding.check.rawValue)"
        found.insert(key)
        guard !auditLogged.contains(key) else { continue }
        let saved = saveAudit(s, finding, now: now)
        logLine(
          "audit: \(s.name) (\(s.id)): \(finding.check.rawValue): \(finding.text)\(saved.map { "; \($0)" } ?? "")")
      }
    }
    auditLogged = found
  }

  /// Saves the finding and the summary it came from. Returns the file's path, or nil when the write failed.
  private func saveAudit(_ s: SessionSummary, _ finding: InboxAudit.Finding, now: Int64) -> String? {
    let path = "\(home.audit)/\(Self.auditName(s.id, finding.check, at: now))"
    do {
      let json: JSON = ["finding": try JSON(encoding: finding), "summary": try JSON(encoding: s)]
      try FileManager.default.createDirectory(atPath: home.audit, withIntermediateDirectories: true)
      try Data(json.text.utf8).write(to: URL(fileURLWithPath: path))
      return path
    } catch {
      logLine("can't save the audit of \(s.id): \(error)")
      return nil
    }
  }

  /// The name of the file that `saveAudit` writes: `<id>-<check>-<time>.json`.
  static func auditName(_ id: String, _ check: InboxAudit.Check, at t: Int64) -> String {
    "\(id)-\(check.rawValue)-\(t).json"
  }

  /// The session's id and the time in a name that `auditName` made, or nil for another name.
  static func parseAuditName(_ name: String) -> (id: String, t: Int64)? {
    guard name.hasSuffix(".json") else { return nil }
    // A check has dashes, and an id has none.
    let parts = name.dropLast(".json".count).split(separator: "-")
    guard parts.count > 2, let t = Int64(parts.last!) else { return nil }
    return (String(parts[0]), t)
  }

  /// The summary in the audit file, or nil when the file doesn't decode or is about another session.
  static func auditedSummary(_ path: String, of id: String) -> SessionSummary? {
    guard let data = FileManager.default.contents(atPath: path),
      let summary = JSON.parse(data)?["summary"].flatMap({ try? JSONCoding.convert($0, to: SessionSummary.self) })
    else { return nil }
    return summary.id == id ? summary : nil
  }
}
