import Foundation
import SwitchboardCore

/// One stay of a session on screen.
struct SessionLook {
  let session: String
  /// Waits for the selection to rest, then tells sbd.
  let rest: Task<Void, Never>
}

/// Telling sbd that the user looks at a session, which starts the brief of its PR when the brief is missing or old.
extension BoardModel {
  /// The work session that the detail pane or the Inbox shows, also while the app is in the background.
  private var onScreen: SessionSummary? {
    guard !showsMultiSelectionPane else { return nil }
    let id: String? =
      switch location.place {
      case .session(let id): id
      case .inbox(let id): id
      case .board, .issues, .loops, .selfDriving, .source: nil
      }
    // A docket row and a follow-up that waits to start run no claude and have no PR of their own.
    return summary(id).flatMap { $0.kind == .work && $0.runsClaude ? $0 : nil }
  }

  /// Whether the view that shows the session sends `open`, which tells sbd the same.
  private func viewSendsOpen(_ s: SessionSummary) -> Bool {
    s.hasTerminals
      && (selection == s.id || TriageDetail.pane(for: s, showingTerminal: showingTerminal) == .terminal)
  }

  /// Starts a look when another session came on screen, or the same one after the app was in the background. Each
  /// refresh calls it, and so does each change of the location and each `noteFront`.
  func noteLook() {
    let session = onScreen
    if openedOnScreen != session?.id { openedOnScreen = nil }
    let shown = isAppActive() && showsMainWindow() ? session : nil
    guard look?.session != shown?.id else { return }
    look?.rest.cancel()
    look = shown.map { s in
      let rest = Task { @MainActor [weak self] in
        try? await Task.sleep(for: TerminalConnection.rest(live: s.live))
        if !Task.isCancelled { self?.lookRested(s.id) }
      }
      return SessionLook(session: s.id, rest: rest)
    }
  }

  /// Sends `brief` once per look, except for the look whose view sends `open`. The view sends no other `open` when the
  /// user comes back to the app.
  private func lookRested(_ id: String) {
    // The app can go to the background without a call of `noteLook`.
    noteLook()
    guard look?.session == id, let s = onScreen else { return }
    if viewSendsOpen(s), openedOnScreen != id {
      openedOnScreen = id
      return
    }
    perform("brief", ["session": .string(id)], failed: { NSLog("brief \(id): \($0)") })
  }
}
