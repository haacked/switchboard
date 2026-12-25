import Foundation
import SwitchboardCore

/// `sb done-worktree [on|off]`.
func doneWorktree(_ a: Args) {
  var args: [String: JSON] = [:]
  switch a.positional {
  case []: break
  case ["on"]: args["remove"] = true
  case ["off"]: args["remove"] = false
  default: die("done-worktree takes on or off")
  }
  if !args.isEmpty {
    // A session that read injected instructions could otherwise have sbd delete the user's worktrees.
    refuseInsideAgent("done-worktree on|off needs the user, so it doesn't run inside Claude Code")
  }
  guard let status = resultUnlessJSON(a, "done-worktree", args, as: DoneWorktreeStatus.self) else { return }
  for line in status.lines { print(line.printable) }
}
