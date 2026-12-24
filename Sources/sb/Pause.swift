import Foundation
import SwitchboardCore

/// `by`, and `from` when Claude runs the command inside a session.
func whoAsks() -> [String: JSON] {
  fromArg.merging(["by": .string(author.rawValue)]) { $1 }
}

/// `sb pause <session|project> [--until WHEN] [--reason R] [--message M] [--remind-after WHEN] [--json]`, or
/// `sb resume <session|project> [--message M | --prompt M] [--json]`, with `--project P` in place of the ref. Each flag in
/// `flags` that is given goes to sbd under its request field. sbd reads WHEN on its own clock, and refuses `--message`
/// with `--prompt`.
///
/// It sends the ref as `session`, which sbd reads as a project when no session matches it, or `--project` as
/// `group`. A project prints one line per session, such as `paused  s4k2p  flag-cache`.
func targetCommand(_ op: String, _ a: Args, flags: [String: String]) {
  var args = whoAsks().merging(a.strings(flags)) { $1 }
  if let group = a.values["--project"] {
    if !a.positional.isEmpty { die("\(op) takes a session or --project, not both") }
    args["group"] = .string(group)
  } else {
    args["session"] = .string(a.session(op))
  }
  // A resume can check out a whole repo when the session's worktree is gone.
  let timeout = op == "resume" ? 300 : SlackPoll.setTimeout(op: op, args: args)
  guard let result = resultUnlessJSON(a, op, args, timeout: timeout) else { return }
  guard result["sessions"] != nil else {
    var session = summary(result)
    // The note lists the deleted paths of the resume.
    if result["returned_files"] != nil, var record = session.doneWorktree?.value {
      record.deleted = nil
      session.doneWorktree = Box(record)
    }
    printSession(session)
    if let note = result["note"]?.string { print(note.printableLines) }
    return
  }
  for row in decode(result, as: PauseReport.self).sessions {
    let what = row.result.rawValue.replacingOccurrences(of: "_", with: " ")
    print("\(what)  \(row.session)  \(row.name)\(row.error.map { ": \($0)" } ?? "")".printable)
  }
}

/// `sb pause <session> --remind-again WHEN` or `sb pause <session> --clear-reminder`, which change only the
/// reminder of a paused session. Each refuses every other `pause` flag.
func pauseReminderCommand(_ a: Args) {
  let again = a.values["--remind-again"]
  let clear = a.switches.contains("--clear-reminder")
  if again != nil && clear { die("--remind-again and --clear-reminder don't go together") }
  refuseOtherPauseFlags(a, mode: clear ? "--clear-reminder" : "--remind-again", changes: "the reminder")
  var extra = whoAsks()
  if let again { extra["at"] = .string(again) } else { extra["clear"] = true }
  sessionCommand("pause-reminder", a, extra: extra)
}

/// `sb pause <session> --keep-waiting`, which drops the answer that sbd found for the session's Slack condition and
/// keeps the pause. It refuses every other `pause` flag.
func pauseKeepWaitingCommand(_ a: Args) {
  refuseOtherPauseFlags(a, mode: "--keep-waiting", changes: "the answer")
  sessionCommand("pause-keep-waiting", a, extra: whoAsks())
}

/// Ends sb when `a` has a `pause` flag other than `mode`, the flag of a command that changes only one part of a
/// pause.
private func refuseOtherPauseFlags(_ a: Args, mode: String, changes part: String) {
  let valued = ["--until", "--reason", "--message", "--remind-after", "--remind-again", "--project"]
  let switches = ["--clear-reminder", "--keep-waiting"]
  let given = valued.filter { a.values[$0] != nil } + switches.filter { a.switches.contains($0) }
  if let flag = given.first(where: { $0 != mode }) {
    die("\(mode) changes only \(part), so it doesn't go with \(flag)")
  }
}

/// The `paused:` line of `sb get`, such as `paused:  by Manager 5m ago: free CPU; 2 messages held`. While claude
/// still runs, the line says when it stops, such as `; stops after the current tool call`. Once the session woke, the
/// line ends with why, such as `; woke: CI failed`.
func printPause(_ s: SessionSummary) {
  guard let pause = s.pause else { return }
  let count = s.heldMessages ?? 0
  let stops = s.pauseStopNote.map { "; \($0)" } ?? ""
  let held = count == 0 ? "" : "; \(count) message\(count == 1 ? "" : "s") held"
  let woke = s.pauseWake.map { "; woke: \($0)" } ?? ""
  print("  paused:  by \(pause.byText) \(ago(pause.since)) ago\(pause.detail)\(stops)\(held)\(woke)".printable)
}

/// The `at turn end:` line of `sb get`, which says what the session asked sbd to do once its turn ends.
func printAtTurnEnd(_ s: SessionSummary) {
  guard let action = s.atTurnEnd?.value, !action.isEmpty else { return }
  print("  at turn end:  \(action.line)".printable)
}

/// The `queued:` line of `sb get` for a session that is not paused and has messages in sbd's queue. A paused
/// session counts them on its `paused:` line.
func printQueue(_ s: SessionSummary) {
  guard s.pause == nil, let count = s.heldMessages, count > 0 else { return }
  let waits = count == 1 ? "1 message waits" : "\(count) messages wait"
  let wait =
    if s.pendingPause != nil {
      "for the resume, because the session pauses when its turn ends"
    } else if s.live {
      "for the turn to end"
    } else if s.claudePid != nil {
      "for claude to start"
    } else {
      "for claude's next start. sb open \(s.id) starts it"
    }
  print("  queued:  \(waits) \(wait)")
}
