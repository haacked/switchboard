import Foundation
import SwitchboardCore

/// A session's shell pane. A shell that exits, as after `exit` or Ctrl-D,
/// closes the pane. sbd then starts no shell for the session until the user
/// opens one. The Claude pane never changes here.
extension Service {
  /// The `shell` request: `open` true starts the shell pane, and false ends it.
  func shellRequest(_ args: JSON, origin: RequestOrigin = .mac) throws -> JSON {
    let id = try lookup(args)
    guard let open = args["open"]?.bool else { throw APIError("shell needs open true or false") }
    guard let session = entries[id]?.session else { throw APIError("no session \(id)") }
    // A closed flag saved on an unstarted follow-up would keep its shell closed after `followup start`.
    try requireFolder(session)
    if open {
      try openShell(id)
    } else {
      try closeShell(id)
    }
    return try JSON(encoding: summary(id, for: origin))
  }

  /// Records the shell as closed and ends its tmux session, which also ends
  /// each terminal attached to it. A snapshot that began before the kill can
  /// no longer replace the pane list, so it can't show the pane again. On a
  /// host, the pane stays in the snapshot unless the host answered the close. A close that sbd did not send leaves a
  /// live shell recorded as it was.
  func closeShell(_ id: String) throws {
    let wasOpen = entries[id]?.session.shellClosed != true
    let exited = paneRow(id, .shell)?.dead == true
    if wasOpen {
      do {
        try update(id, keepUnsaved: exited) { $0.shellClosed = true }
      } catch  where exited {
        // A throw would only keep the dead pane and fail the session's terminals.
        logLine("can't save that the shell of \(id) exited: \(error)")
      }
    }
    do { try closePane(id, .shell, at: site(of: id)) } catch let unsent where unsent.sentNothingToHost {
      if wasOpen, !exited {
        logFailure("can't save that the shell of \(id) is still open") {
          try update(id, keepUnsaved: true) { $0.shellClosed = nil }
        }
      }
      throw unsent
    }
    markKilled(paneName(id, .shell))
  }

  /// Starts the shell, then records it as open. A shell that fails to start stays closed. While claude is stopped, it
  /// throws when a resume must finish with the folder first.
  func openShell(_ id: String) throws {
    if claudeState(id) == .stopped, let session = entries[id]?.session { try requireResumedFolder(session) }
    try startShell(id)
    if entries[id]?.session.shellClosed == true { try update(id, keepUnsaved: true) { $0.shellClosed = nil } }
  }

  /// Starts a missing shell pane, and starts a dead one again.
  func startShell(_ id: String) throws {
    guard let session = entries[id]?.session else { throw APIError("no session \(id)") }
    let name = paneName(id, .shell)
    let terminals = try site(for: session).terminals()
    switch paneRow(id, .shell) {
    case nil:
      try terminals.create(name, cwd: session.cwd, env: newPaneEnv(id))
    case let row? where row.dead:
      try terminals.respawn(name, cwd: session.cwd, env: newPaneEnv(id), command: nil)
    default:
      return
    }
    markStarting(name)
    // A claude that starts in the new shell inherits SB_SESSION_ID. `hook` reads the shell's pid to tell that claude
    // from the Claude pane's own, so sbd records the pid before the next snapshot does.
    if session.host == nil, let pid = terminals.panePid(name) { mac.snapshot.panes[name]?.pid = pid }
  }

  /// Records a closed shell on a session that starts for the first time while the open-shell setting is off. A
  /// follow-up calls it when it starts, not when it is added, so it takes the setting of that moment.
  func applyOpenShellSetting(to session: inout Session) {
    if !openShellByDefault { session.shellClosed = true }
  }

  /// Closes each shell pane whose shell exited.
  func closeExitedShells() {
    for id in entries.keys where paneRow(id, .shell)?.dead == true {
      try? closeShell(id)
    }
  }
}
