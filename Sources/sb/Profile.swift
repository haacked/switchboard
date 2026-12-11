import Foundation
import SwitchboardCore

/// `sb profile [set --name X --pronouns X --role X --time-zone X --notes X]`. An empty value clears a field.
func profile(_ a: Args) {
  var args: [String: JSON] = [:]
  switch a.positional {
  case []: break
  case ["set"]:
    let flags = [
      "--name": "name", "--pronouns": "pronouns", "--role": "role", "--time-zone": "timeZone", "--notes": "notes",
    ]
    var fields: [String: JSON] = [:]
    for (flag, key) in flags { if let value = a.values[flag] { fields[key] = .string(value) } }
    guard !fields.isEmpty else { die("profile set takes --name, --pronouns, --role, --time-zone, or --notes") }
    refuseInsideAgent("profile set needs the user, so it doesn't run inside Claude Code")
    args["profile"] = .object(fields)
  default: die("profile takes no argument, or set")
  }
  guard let result = resultUnlessJSON(a, "profile", args, as: UserProfile.self) else { return }
  guard let block = result.promptBlock else { return print("Your profile is empty. Set it with `sb profile set`.") }
  print(block)
  if !args.isEmpty { print("Sessions get it the next time claude starts in them.") }
}

/// `sb stats [--refresh]`: sessions started, PRs merged, and PRs reviewed by day, week, and month.
func stats(_ a: Args) {
  let args = StatsBuckets.requestArgs(calendar: .current, refresh: a.switches.contains("--refresh"))
  guard let result = resultUnlessJSON(a, "stats", args, timeout: 120, as: UserStats.self) else { return }
  let format = DateFormatter()
  format.dateFormat = "yyyy-MM-dd"
  for period in StatsPeriod.allCases {
    print("\(period.rawValue):")
    print("  start        sessions  merged  reviewed")
    for b in result[period] {
      let start = format.string(from: Date(timeIntervalSince1970: Double(b.start) / 1000))
      let merged = b.merged.map(String.init) ?? "-"
      let reviewed = b.reviewed.map(String.init) ?? "-"
      print("  \(start)  \(pad(String(b.sessions), 8))  \(pad(merged, 6))  \(pad(reviewed, 8))")
    }
  }
  print("streak: \(result.streak()) days")
  if let since = result.since { print("counting sessions since \(Wait.formatTime(since))") }
  if let error = result.githubError { print("no PR counts: \(error)") }
}

private func pad(_ s: String, _ width: Int) -> String {
  String(repeating: " ", count: max(0, width - s.count)) + s
}
