import Foundation
import SwitchboardCore

/// `sb activity [on|off|status|report|metrics|clear] [--since 3d] [--weeks 8]`.
func activity(_ a: Args) {
  switch a.positional.first ?? "status" {
  case "on": activityStatus(a, call("activity", ["enabled": true]))
  case "off": activityStatus(a, call("activity", ["enabled": false]))
  case "status": activityStatus(a, call("activity"))
  case "clear":
    let result = call("activity-clear")
    if !a.json { print("deleted the activity log, the daily counts, and the Inbox items") }
    activityStatus(a, result)
  case "report": activityReport(a)
  case "metrics": activityMetrics(a)
  default: die("activity takes on, off, status, report, metrics, or clear")
  }
}

private func activityStatus(_ a: Args, _ result: JSON) {
  if a.json { return printJSON(result) }
  let status = decode(result, as: ActivityStatus.self)
  var line = "the activity log is \(status.enabled ? "on" : "off"), with \(status.events) events"
  if let oldest = status.oldest { line += " since \(Wait.formatTime(oldest))" }
  print(line)
}

private func activityReport(_ a: Args) {
  guard let result = resultUnlessJSON(a, "activity-report", sinceArgs(a.values["--since"])) else { return }
  let report = decode(result, as: ActivityReport.self)
  let window =
    report.since.map { "since \(Wait.formatTime($0))" }
    ?? "in the last \(ActivityLog.retentionMs / Attention.dayMs) days"
  print("the activity log is \(report.enabled ? "on" : "off"), with \(report.events) events \(window)")
  section("resumes, from launch to SessionStart", report.resumes) { r in
    timingRow("\(r.trigger) (\(r.userCaused ? "you" : "sbd"))", r.count, r.medianMs, r.p90Ms, r.maxMs)
  }
  section("time to a usable terminal", report.terminalReady) {
    timingRow($0.name, $0.count, $0.medianMs, $0.p90Ms, $0.maxMs)
  }
  section("time in each place while the app was in front", report.places) { p in
    "  \(pad(p.place))\(String(format: "%4d", p.visits)) visits  \(minutes(p.ms))"
  }
  section("how you moved between places", report.navigation) { countRow($0) }
  section("commands, by the input that ran them", report.commands) { c in
    let vias = c.vias.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map { "\($0.key) \($0.value)" }
    return "  \(pad(c.name))\(String(format: "%4d", c.count))  \(vias.joined(separator: ", "))"
  }
  if report.sends > 0 {
    print("")
    print("messages you wrote: \(report.sends), with \(report.repeatedSends.count) texts sent more than once")
    for r in report.repeatedSends {
      let to = r.sessions > 0 ? "to \(r.sessions) sessions" : "as project messages"
      print("  \(r.count) times \(to), closest \(seconds(r.minGapMs)) apart")
    }
  }
  section("errors", report.errors) { countRow($0) }
  section("window sizes", report.windowSizes) { countRow($0) }
}

/// One row per metric and one column per week.
private func activityMetrics(_ a: Args) {
  var args: [String: JSON] = [:]
  if let text = a.values["--weeks"] {
    guard let weeks = Int(text), weeks > 0 else { die("--weeks takes a whole number of 1 or more") }
    args["weeks"] = .number(Double(weeks))
  }
  guard let result = resultUnlessJSON(a, "activity-metrics", args) else { return }
  let report = decode(result, as: ActivityMetrics.self)
  if !report.enabled { print("the activity log is off, so these metrics don't grow") }
  guard let last = report.weeks.last else { return print("no activity is counted yet") }
  func row(_ name: String, _ cells: [String]) -> String {
    name.padding(toLength: 26, withPad: " ", startingAt: 0)
      + cells.map { String(repeating: " ", count: max(1, 16 - $0.count)) + $0 }.joined()
  }
  print(row("week of", report.weeks.map { $0.start + ($0.partial ? "*" : "") }))
  for (i, metric) in last.metrics.enumerated() { print(row(metric.name, report.weeks.map { cell($0.metrics[i]) })) }
  if report.weeks.contains(where: \.partial) { print("* part of a week") }
}

/// The value with its sample size, such as `64% (617)`.
private func cell(_ m: MetricValue) -> String {
  if m.tooFew { return "too few (\(m.samples))" }
  guard let value = m.value else { return "-" }
  switch m.unit {
  case .share: return "\(Int((value * 100).rounded()))% (\(m.samples))"
  case .per100, .perDay: return String(format: "%.1f (%d)", value, m.samples)
  case .milliseconds:
    let time = value < 60_000 ? seconds(Int64(value)) : String(format: "%.1f min", value / 60_000)
    return "\(time) (\(m.samples))"
  case .count: return "\(m.samples)"
  }
}

private func section<T>(_ title: String, _ rows: [T], _ line: (T) -> String) {
  guard !rows.isEmpty else { return }
  print("")
  print("\(title):")
  for row in rows { print(line(row)) }
}

private func pad(_ s: String) -> String { s.padding(toLength: 22, withPad: " ", startingAt: 0) }

private func timingRow(_ name: String, _ count: Int, _ median: Int64, _ p90: Int64, _ max: Int64) -> String {
  "  \(pad(name))\(String(format: "%4d", count))  median \(seconds(median))  p90 \(seconds(p90))  max \(seconds(max))"
}

private func countRow(_ c: ActivityCount) -> String { "  \(pad(c.name))\(String(format: "%4d", c.count))" }

private func seconds(_ ms: Int64) -> String { String(format: "%.1f s", Double(ms) / 1000) }

private func minutes(_ ms: Int64) -> String { String(format: "%.0f min", Double(ms) / 60_000) }

/// The `durationMs` of a report request for a `--since` duration such as 3d, or none without one.
func sinceArgs(_ since: String?) -> [String: JSON] {
  guard let since else { return [:] }
  guard let ms = Wait.durationMs(since) else { die("--since takes a duration such as 1w, 3d, or 12h") }
  return ["durationMs": .number(Double(ms))]
}
