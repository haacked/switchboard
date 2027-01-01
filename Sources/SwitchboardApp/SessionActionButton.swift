import SwiftUI
import SwitchboardCore

/// The buttons at the end of a session's header: the actions that the user takes most, the side panel, and ⋯ for the
/// other actions.
struct SessionHeaderActions: View {
  let session: SessionSummary
  let sidePanel: SidePanelToggle
  /// Asks for the session's removal. Nil leaves out the actions, as above an Inbox card.
  let requestRemoval: (() -> Void)?

  var body: some View {
    HStack(spacing: 1) {
      if let requestRemoval {
        let actions = SessionActions.list(for: session)
        ForEach(actions.filter(\.showsInHeader), id: \.self) {
          SessionActionButton(session: session, action: $0, requestRemoval: requestRemoval)
        }
        sidePanel
        MoreActionsButton(
          session: session, actions: actions.filter { !$0.showsInHeader }, requestRemoval: requestRemoval)
      } else {
        sidePanel
      }
    }
    .headerButtons()
    .toggleStyle(.button)
    .fixedSize()
  }
}

/// Opens a popover, not a menu, for the same reason as Recent Places.
private struct MoreActionsButton: View {
  let session: SessionSummary
  let actions: [SessionAction]
  let requestRemoval: () -> Void
  @State private var showing = false

  var body: some View {
    if !actions.isEmpty {
      Button {
        showing.toggle()
      } label: {
        Label("More Actions", systemImage: "ellipsis.circle")
      }
      .help("Stop, clean up, or remove the session")
      .actionAnchor(.moreActions)
      .popover(isPresented: $showing, arrowEdge: .bottom) {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(actions, id: \.self) { action in
            SessionActionButton(session: session, action: action, requestRemoval: requestRemoval) { showing = false }
          }
        }
        .buttonStyle(PopoverRowStyle())
        .padding(8)
        .frame(minWidth: 200)
      }
    }
  }
}

private struct PopoverRowStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .labelStyle(.titleAndIcon)
      .foregroundStyle(configuration.role == .destructive ? ProblemTone.failed.text : Ink.primary)
      .opacity(isEnabled ? 1 : 0.4)
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: Radius.small).fill(Ink.primary.opacity(configuration.isPressed ? 0.12 : 0))
      )
      .contentShape(Rectangle())
  }
}

/// The button or menu of one of a session's actions.
struct SessionActionButton: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let action: SessionAction
  let requestRemoval: () -> Void
  /// Runs before the action, for a popover that the press closes.
  var willRun: () -> Void = {}

  var body: some View {
    control.actionAnchor(action.anchor)
  }

  /// The Session menu's shortcuts act on the selected session, so a session shown beside the Inbox has none.
  private func help(_ shortcut: AppShortcut, _ text: String) -> String {
    model.selection == session.id ? shortcut.help(text) : text
  }

  private func run(_ act: () -> Void) {
    willRun()
    act()
  }

  @ViewBuilder private var control: some View {
    switch action {
    case .run(.resumePaused):
      Button("Resume", systemImage: "play.circle") { run { model.resume(session.id) } }
        .help(PauseBanner.resumeHelp(session))
    case .run(.stop):
      Button(session.stopTitle, systemImage: "stop.circle") { run { model.stop(session.id) } }
        .help(help(.stopClaude, BoardModel.stopHelp))
    case .run(.startNow):
      Button("Start Now", systemImage: "play.circle") { run { model.startNow(session.id) } }
        .disabled(model.startingNow.contains(session.id))
        .help(BoardModel.startNowHelp)
    case .run(.restart):
      Button(session.resumeTitle, systemImage: "arrow.clockwise.circle") { run { model.resume(session.id) } }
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
      ) { run { model.setDone(session.id, !marked) } }
      .help(
        help(
          .markDone,
          marked
            ? "Mark the session not done. It returns to its own project on the board, and to the Inbox if it needs you or claude can continue."
            : "Mark the session done. It leaves the Inbox and moves to Done on the board. When Settings says so, sbd stops claude, removes the session's worktree, and makes it again on a resume."
        ))
    case .cleanUp:
      Button("Clean Up…", systemImage: "sparkles") { run { model.confirmingCleanup = session.id } }
        .disabled(model.cleaningUp.contains(session.id))
        .help("Delete the worktree and the local branch of the merged PR. The session stays in Done.")
    case .delete:
      Button("Remove Session…", systemImage: "trash", role: .destructive) { run(requestRemoval) }
        .help("Remove the session. Asks you to confirm first.")
    }
  }
}

extension SessionSummary {
  /// The header's and the context menu's titles name the session's agent. The menu bar's Session menu keeps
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

  /// Whether the header has a button for the action. The others are in its ⋯ popover.
  var showsInHeader: Bool {
    switch self {
    case .run(.stop), .cleanUp, .delete: false
    case .run(.resumePaused), .run(.startNow), .run(.restart), .pause, .done: true
    }
  }
}
