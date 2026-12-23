import Foundation
import SwitchboardCore

/// `sb profile`: prints the profile. Only the app changes it.
func profile(_ a: Args) {
  guard a.positional.isEmpty else { die("profile takes no argument") }
  guard let result = resultUnlessJSON(a, "profile", as: UserProfile.self) else { return }
  print(result.promptBlock ?? "Your profile is empty. Set it in the You panel of the Switchboard app.")
}

/// `sb stats [--refresh]`: sessions started, PRs merged, PRs reviewed, and the interventions and tokens of merged
/// sessions, by day, week, and month.
func stats(_ a: Args) {
  let args = StatsBuckets.requestArgs(calendar: .current, refresh: a.switches.contains("--refresh"))
  guard let result = resultUnlessJSON(a, "stats", args, timeout: 120, as: UserStats.self) else { return }
  let format = DateFormatter()
  // sbd buckets by the Gregorian calendar, whichever calendar System Settings names.
  format.calendar = Calendar(identifier: .gregorian)
  format.locale = Locale(identifier: "en_US_POSIX")
  format.dateFormat = "yyyy-MM-dd"
  for period in StatsPeriod.allCases {
    print("\(period.rawValue):")
    print("  start        sessions  merged  reviewed  merged sessions  unattended  interventions each  tokens each")
    for b in result[period] {
      let start = format.string(from: Date(timeIntervalSince1970: Double(b.start) / 1000))
      let merged = b.merged.map(String.init) ?? "-"
      let reviewed = b.reviewed.map(String.init) ?? "-"
      let m = b.mergedSessions
      let took = [
        pad(String(m?.sessions ?? 0), 15), pad(m.map { String($0.unattended) } ?? "-", 10),
        pad(m.map { StatsFormat.average($0.interventionsPerSession) } ?? "-", 18),
        pad(m?.tokensPerSession.map(StatsFormat.tokens) ?? "-", 11),
      ].joined(separator: "  ")
      print("  \(start)  \(pad(String(b.sessions), 8))  \(pad(merged, 6))  \(pad(reviewed, 8))  \(took)")
    }
  }
  print("streak: \(result.streak()) days")
  if let since = result.since { print("counting sessions since \(Wait.formatTime(since))") }
  if result.readingTokens == true { print("sbd is still reading transcripts, so the tokens can be too low") }
  if let error = result.githubError { print("no PR counts: \(error)") }
}

private func pad(_ s: String, _ width: Int) -> String {
  String(repeating: " ", count: max(0, width - s.count)) + s
}
