import Foundation
import SwitchboardCore

/// `sb auto-remove [off|DAYS]`.
func autoRemove(_ a: Args) {
  let max = Config.maxRemoveDoneAfterDays
  var args: [String: JSON] = [:]
  switch a.positional {
  case []: break
  case ["off"]: args["days"] = 0
  default:
    guard a.positional.count == 1, let days = Int(a.positional[0]), (0...max).contains(days) else {
      die("auto-remove takes off or a whole number of days from 0 to \(max)")
    }
    args["days"] = .number(Double(days))
  }
  if !args.isEmpty {
    // A session that read injected instructions could otherwise have sbd delete the user's sessions.
    refuseInsideAgent("auto-remove off|DAYS needs the user, so it doesn't run inside Claude Code")
  }
  guard let status = resultUnlessJSON(a, "auto-remove", args, as: AutoRemoveStatus.self) else { return }
  print(AutoRemoveStatus.sentence(status.days))
  guard let run = status.lastRun else { return }
  print("The last sweep, \(ago(run.at)), queued \(run.queued.count) and skipped \(run.skipped.count).")
  for id in run.queued { print("  queued \(id)".printable) }
  for s in run.skipped { print("  skipped \(s.id)  \(s.name): \(s.reason)".printable) }
}
