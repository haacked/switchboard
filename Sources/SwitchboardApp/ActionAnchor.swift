import SwiftUI

/// The actions of the main window, by the names that `bin/test-gui` uses for them.
enum ActionAnchor: String {
  case back = "nav-back"
  case forward = "nav-forward"
  case recentPlaces = "nav-history"
  case addExtension = "tab-add"
  case filter = "session-filter"
  case account = "action-account"
  case you = "action-you"
  case settings = "action-settings"
  case newSession = "action-new-session"
  case sidePanel = "action-side-panel"
  /// Opens the popover of the session actions that the header doesn't show.
  case moreActions = "action-more"
  case stop = "action-stop"
  case startNow = "action-start-now"
  /// Resume for a paused session.
  case resumePaused = "action-resume-paused"
  /// Resume for a session whose agent is stopped.
  case restart = "action-resume"
  case pause = "action-pause"
  case markDone = "action-mark-done"
  case markNotDone = "action-mark-not-done"
  case cleanUp = "action-clean-up"
  case remove = "action-remove"
}

extension View {
  /// Names the control of `action` for the GUI checks.
  func actionAnchor(_ action: ActionAnchor) -> some View { clickAnchor(action.rawValue) }
}
