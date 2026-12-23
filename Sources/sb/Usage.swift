import Foundation
import SwitchboardCore

func usageCommand(_ a: Args) {
  switch a.positional.first {
  case "headless": return headlessUsage(a)
  case "sessions": return sessionTokens(a)
  default: break
  }
  guard let result = resultUnlessJSON(a, "usage", ["refresh": true], timeout: 90) else { return }
  let readings = decode(result, as: [AccountUsage].self)
  for (i, reading) in readings.enumerated() {
    if i > 0 { print("") }
    let folder = (reading.folder as NSString).abbreviatingWithTildeInPath
    print(
      ([reading.name, reading.agent.rawValue, reading.email].compactMap { $0 } + [folder]).joined(separator: " · "))
    if let error = reading.error { print("  ✗ \(error)") }
    for limit in reading.limits { print(usageRow(limit)) }
    if let credits = reading.credits { print("  \(credits.summary())") }
    if let note = reading.noLimitsNote { print("  \(note)") }
    if let reported = reading.reported() { print("  \(reported)") }
  }
}

func usageRow(_ limit: UsageLimit) -> String {
  let percent = Int(limit.percent.rounded())
  let filled = min(20, max(0, Int((limit.percent / 5).rounded())))
  let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: 20 - filled)
  var row =
    "  \(limit.label.padding(toLength: 20, withPad: " ", startingAt: 0))\(String(format: "%3d%%", percent))  \(bar)"
  if let resets = limit.resetsAt {
    row += "  resets \(Wait.formatTime(resets)) (\(Usage.until(resets)))"
  }
  return row
}

/// `sb usage headless [--since 7d]`: the calls and tokens of sbd's own `claude -p` calls, per day and kind.
private func headlessUsage(_ a: Args) {
  let since = a.values["--since"] ?? "7d"
  guard let result = resultUnlessJSON(a, "headless-usage", sinceArgs(since)) else { return }
  let report = decode(result, as: HeadlessUsageReport.self)
  guard !report.rows.isEmpty else { return print("sbd made no claude -p calls in the last \(since)") }
  report.table.forEach { print($0) }
}

/// `sb usage sessions [--since 7d]`: the requests and tokens of each session, removed ones included.
private func sessionTokens(_ a: Args) {
  let since = a.values["--since"] ?? "7d"
  guard let result = resultUnlessJSON(a, "session-tokens", sinceArgs(since), timeout: 60) else { return }
  let report = decode(result, as: SessionTokensReport.self)
  if report.reading { print("sbd is still reading transcripts, so these totals can be too low. Run this again later.") }
  guard !report.sessions.isEmpty else { return print("no session used tokens or needed you in the last \(since)") }
  report.table.forEach { print($0) }
}
