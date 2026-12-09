import Foundation
import SwitchboardCore

/// Whether an agent or a script schedule's run runs this `sb`. Claude Code sets `CLAUDECODE` for the commands it
/// runs, and a set but empty one counts, because a host's shim forwards a set variable as it is. Codex sets no
/// `CLAUDECODE`, and its model's shell has `CODEX_THREAD_ID`. sbd sets `SB_SCHEDULE_RUN` for a script's run. sbd
/// decides who sent each request itself, so this check only lets `sb` refuse early and name the sending session.
func insideAgent() -> Bool {
  let env = ProcessInfo.processInfo.environment
  return env["CLAUDECODE"] != nil || env["CODEX_THREAD_ID"]?.isEmpty == false || env[ScheduleRun.marker] != nil
}

/// Whether a script schedule's run, and not an agent's command inside it, runs this `sb`.
func insideScriptRunOnly() -> Bool {
  let env = ProcessInfo.processInfo.environment
  return env[ScheduleRun.marker] != nil && env["CLAUDECODE"] == nil
}
