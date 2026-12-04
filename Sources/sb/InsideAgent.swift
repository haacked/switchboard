import Foundation

/// Whether an agent runs this `sb`. Claude Code sets `CLAUDECODE` for the commands it runs, and a set but empty one
/// counts, because a host's shim forwards a set variable as it is. Codex sets no `CLAUDECODE`, and its model's shell
/// has `CODEX_THREAD_ID`. sbd starts the panes without either, so a command typed in a session's shell is the user's.
func insideAgent() -> Bool {
  let env = ProcessInfo.processInfo.environment
  return env["CLAUDECODE"] != nil || env["CODEX_THREAD_ID"]?.isEmpty == false
}
