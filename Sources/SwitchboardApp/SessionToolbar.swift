import SwiftUI
import SwitchboardCore

/// A session's actions as window toolbar items, which show while its session view does.
struct SessionToolbarItems: ToolbarContent {
  let session: SessionSummary
  let sidePanel: SidePanelToggle
  let requestRemoval: () -> Void

  var body: some ToolbarContent {
    let actions = SessionActions.list(for: session)
    // At 1024 pt the toolbar can move its last items into the overflow menu. The side panel has no menu item or
    // shortcut, so its button comes first.
    ToolbarItem { sidePanel }
    ToolbarItemGroup {
      ForEach(actions.filter(\.changesStatus), id: \.self) { button($0) }
    }
    ToolbarItemGroup {
      ForEach(actions.filter { !$0.changesStatus }, id: \.self) { button($0) }
    }
  }

  private func button(_ action: SessionAction) -> SessionActionButton {
    SessionActionButton(session: session, action: action, requestRemoval: requestRemoval)
  }
}

/// The button or menu of one of a session's actions.
struct SessionActionButton: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let action: SessionAction
  let requestRemoval: () -> Void

  var body: some View {
    control.actionAnchor(action.anchor)
  }

  /// The Session menu's shortcuts act on the selected session, so a session shown beside the Inbox has none.
  private func help(_ shortcut: AppShortcut, _ text: String) -> String {
    model.selection == session.id ? shortcut.help(text) : text
  }

  @ViewBuilder private var control: some View {
    switch action {
    case .run(.resumePaused):
      Button("Resume", systemImage: "play.circle") { model.resume(session.id) }
        .help(PauseBanner.resumeHelp(session))
    case .run(.stop):
      Button(session.stopTitle, systemImage: "stop.circle") { model.stop(session.id) }
        .help(help(.stopClaude, BoardModel.stopHelp))
    case .run(.startNow):
      Button("Start Now", systemImage: "play.circle") { model.startNow(session.id) }
        .disabled(model.startingNow.contains(session.id))
        .help(BoardModel.startNowHelp)
    case .run(.restart):
      Button(session.resumeTitle, systemImage: "arrow.clockwise.circle") { model.resume(session.id) }
        .disabled(session.worktreeSetAside != nil)
        .help(
          help(
            .resumeClaude,
            session.needsWorktreeResume
              ? GoneWorktreeView.resumeHelp
              : "Restart \(session.runningAgent.rawValue) in this session. It continues the conversation."))
    case .pause:
      PauseMenuItems(id: session.id, systemImage: "pause.circle")
        .help("Stop claude until you resume it, or until a time you pick.")
    case .done(let marked):
      Button(
        marked ? "Mark Not Done" : "Mark Done",
        systemImage: marked ? "arrow.uturn.backward.circle" : "checkmark.circle"
      ) { model.setDone(session.id, !marked) }
      .help(
        help(
          .markDone,
          marked
            ? "Mark the session not done. It returns to its own project on the board, and to the Inbox if it needs you or claude can continue."
            : "Mark the session done. It leaves the Inbox and moves to Done on the board. When Settings says so, sbd stops claude, removes the session's worktree, and makes it again on a resume."
        ))
    case .cleanUp:
      Button("Clean Up…", systemImage: "sparkles") { model.confirmingCleanup = session.id }
        .disabled(model.cleaningUp.contains(session.id))
        .help("Delete the worktree and the local branch of the merged PR. The session stays in Done.")
    case .delete:
      Button("Remove Session…", systemImage: "trash", role: .destructive, action: requestRemoval)
        .help("Remove the session. Asks you to confirm first.")
    }
  }
}

extension SessionSummary {
  /// The toolbar's and the context menu's titles name the session's agent. The menu bar's Session menu keeps
  /// "Stop Claude" and "Resume Claude", because `AppShortcut` names its items by their titles.
  var stopTitle: String { "Stop \(runningAgent.displayName)" }
  var resumeTitle: String { "Resume \(runningAgent.displayName)" }
}

extension SessionAction {
  fileprivate var anchor: ActionAnchor {
    switch self {
    case .run(.resumePaused): .resumePaused
    case .run(.stop): .stop
    case .run(.startNow): .startNow
    case .run(.restart): .restart
    case .pause: .pause
    case .done(marked: false): .markDone
    case .done(marked: true): .markNotDone
    case .cleanUp: .cleanUp
    case .delete: .remove
    }
  }

  /// Run, Pause, and Done change whether claude runs or whether the session counts as done. The toolbar groups them.
  fileprivate var changesStatus: Bool {
    switch self {
    case .run, .pause, .done: true
    case .cleanUp, .delete: false
    }
  }
}
