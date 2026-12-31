import SwiftUI
import SwitchboardCore

final class SessionViewState: ObservableObject {
  @Published var deleteWorktree = false
  @Published var deleteBranch = false
  @Published var removeOptions: RemoveOptions?
  /// The open to-dos when the user clicked remove. The remove confirmation shows while this is set.
  @Published var removal: TodoDeletion?
  /// Changes each time the shell pane attaches again, which makes SwiftUI create a new terminal.
  @Published var shellAttach = 0
  /// Changes when the Claude pane of a session on a host attaches again after its ssh exited. The view then asks sbd
  /// for the terminals again, and SwiftUI creates a new Claude terminal.
  @Published var terminalRetry = 0
  var claudeTries = AttachTries()
  var shellTries = AttachTries()
  /// False while a group chat's view is too narrow to hold its conversations column beside the terminals.
  @Published var conversationsColumnFits = true
}

/// Counts the exits of a pane's ssh that came soon after the pane started. A host can refuse every attach while
/// its link stays connected, such as an sshd whose `MaxSessions` the link's own shell uses up, and the pane would
/// otherwise start ssh without end.
struct AttachTries {
  /// A pane attaches again on its own until this many exits in a row came within `quick` of the pane's start.
  static let limit = 3
  static let quick: TimeInterval = 10

  private(set) var quickExits = 0

  var gaveUp: Bool { quickExits >= Self.limit }

  /// Records that the pane's ssh exited `lifetime` after the pane started, and returns whether the pane attaches
  /// again. An ssh that ran longer than `quick` was attached, so its exit starts the count again.
  mutating func attachesAgain(after lifetime: TimeInterval) -> Bool {
    quickExits = lifetime < Self.quick ? quickExits + 1 : 0
    return !gaveUp
  }

  mutating func reset() { quickExits = 0 }
}

/// What the session view's terminal task runs again for: another session, the link to its host coming up or going
/// down, sbd finishing the session's box or the reconcile of its host, a lost ssh connection, or a worktree that went or
/// came back.
struct TerminalOpen: Hashable {
  var session: String
  var linkUp: Bool
  /// Whether sbd still prepares the session's host, so it refuses the session's terminals.
  var preparing: Bool
  var retry: Int
  var hasTerminals: Bool

  init(_ session: SessionSummary, retry: Int) {
    self.session = session.id
    linkUp = session.linkUp
    preparing = session.preparing == true
    self.retry = retry
    hasTerminals = session.hasTerminals
  }
}

/// What stands in for the terminals after sbd answered with an error. A read of a busy host can time out while the
/// link stays connected, and no field of the summary changes then, so the user asks again.
struct TerminalErrorView: View {
  let error: String
  let ui: SessionViewState

  var body: some View {
    VStack(spacing: 8) {
      Text("Can't open the terminals: \(error)").foregroundStyle(.secondary).textSelection(.enabled)
      Button("Try Again") { ui.terminalRetry += 1 }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// The strips under a session's header, by the session's kind. A test hosts them without the terminals.
struct SessionStrips: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    if session.kind == .manager { ManagerStatusStrip(session: session) }
    if model.showsOperatorControls(session) { OperatorChatStrip(session: session) }
    if session.kind.isConversation { SchedulesStrip(session: session) }
    KeptDraftsSection(session: session, collapses: true)
  }
}

/// One session of any kind: its state and actions, and the Claude terminal and the shell side by side. The user
/// types to Claude in its terminal. A file dropped on either terminal pastes its path there. A Manager
/// conversation, a group chat, and the operator also show their conversation controls and strips.
struct SessionView: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  /// False in the Inbox, whose detail draws the header above this view. The Inbox also stores apart whether the side
  /// panel shows beside its content.
  var showsHeader = true
  @StateObject private var ui = SessionViewState()
  @StateObject private var connection = TerminalConnection()
  @AppStorage(SidePanel.sessionKey) private var sessionShowsPanel = true
  @AppStorage(SidePanel.inboxKey) private var inboxShowsPanel = false
  @State private var panelPlacement = SidePanel.Placement.over

  var body: some View {
    VStack(spacing: 0) {
      if showsHeader {
        SessionHeader(session: session, conversationsMenu: ui.conversationsColumnFits ? nil : conversationsGroup)
      }
      SessionStrips(session: session)
      // The Inbox lists every proposal above the item that nests this view.
      let proposals =
        model.selection == session.id
        ? session.chat.map { g in model.planProposals.filter { $0.group == g } } ?? [] : []
      if !proposals.isEmpty { PlanProposalList(proposals: proposals) }
      PauseBanner(session: session)
      Divider()
      if session.removal?.state == .failed {
        FailedRemovalActions(session: session).padding(8).frame(maxWidth: .infinity, alignment: .leading)
        Divider()
      }
      CardList(cards: session.cards)
      let terminals = SessionView.terminalsMinWidth(session)
      let group = conversationsGroup
      let columnWidth = { (width: CGFloat) in
        group != nil && GroupConversationsColumn.fits(width: width, beside: terminals)
          ? GroupConversationsColumn.width : 0
      }
      SidePanelSplit(
        session: session, showsBeside: showsPanelBeside.wrappedValue, placement: $panelPlacement,
        contentMinWidth: { terminals + columnWidth($0) },
        focusContent: { if connection.terminals != nil { model.terminalFocus = session.id } }
      ) { width, besidePanel in
        let column = columnWidth(width)
        let columnFits = column > 0
        let limited = besidePanel || columnFits
        HStack(spacing: 0) {
          if columnFits, let group {
            GroupConversationsColumnView(group: group)
            Divider()
          }
          // On macOS 26, a split view that holds only the Claude pane grows past the width it is offered once the
          // terminal attaches, which pushes the panel past the window's edge. The width limit stops it. Without
          // the panel or the column, the frame sets no limit, so the terminals keep their own sizes.
          terminalArea.frame(minWidth: limited ? 0 : nil, maxWidth: limited ? width - column : nil)
            // The card lies over whatever stands in for the terminals too, because the text is nowhere else.
            .overlay(alignment: .top) {
              KeptTextCard(store: model.held, id: session.id) { model.dismissKeptText(session.id) }
            }
        }
        .onChange(of: columnFits, initial: true) {
          if ui.conversationsColumnFits != columnFits { ui.conversationsColumnFits = columnFits }
        }
      }
      // A GeometryReader accepts any width. Without this, the layout above gives the terminals less than
      // their minimum widths, and the shell pane is laid out past the trailing edge.
      .frame(minWidth: SessionView.terminalsMinWidth(session))
    }
    // Every view that observes the model draws again on each assignment, even of the same value.
    .onChange(of: session.id, initial: true) {
      model.shownSessionOwner = ObjectIdentifier(ui)
      if model.shownSession != session.id { model.shownSession = session.id }
    }
    // A request that no view took would otherwise take focus the next time this session shows.
    .onDisappear { [model, ui, id = session.id] in
      model.releaseTerminalFocus(id)
      model.endTerminalWait(id)
      // The next view of this session can appear before this one goes, so only the view that set it clears it.
      if model.shownSessionOwner == ObjectIdentifier(ui) {
        model.shownSessionOwner = nil
        model.shownSession = nil
      }
    }
    .task(id: BoardModel.conversationLogKey(session)) { model.loadConversationLog(session) }
    .task(id: TerminalOpen(session, retry: ui.terminalRetry)) {
      // `open` refuses a session whose worktree is gone, set aside, or waits for a resume.
      guard session.hasTerminals else { return connection.dropTerminals() }
      let before = connection.terminals
      await connection.connect(
        session.id, live: session.live, linkUp: session.linkUp, preparing: session.preparing == true,
        observer: model.terminalObserver(session.id))
      if connection.terminals != before {
        ui.claudeTries.reset()
        ui.shellTries.reset()
      }
    }
    // sbd ended the panes for a removal and then kept the folder in place, so `hasTerminals` never changed.
    .onChange(of: session.keptAfterStop) {
      if session.keptAfterStop {
        connection.dropTerminals()
        ui.terminalRetry += 1
      }
    }
    // sbd starts claude in a pane that it creates then, and a Claude pane that gave up attaching had none.
    .onChange(of: session.live) {
      if session.live, ui.claudeTries.gaveUp {
        ui.claudeTries.reset()
        ui.terminalRetry += 1
      }
    }
    .toolbar {
      SessionToolbarItems(
        model: model, session: session,
        sidePanel: SidePanelToggle(
          model: model, session: session.id, placement: panelPlacement, showsBeside: showsPanelBeside),
        requestRemoval: requestRemoval)
    }
    .sheet(item: $ui.removal) { removeSheet($0) }
    .referenceRepo(session)
  }

  private var showsPanelBeside: Binding<Bool> { showsHeader ? $sessionShowsPanel : $inboxShowsPanel }

  /// The Claude terminal and the shell, or the text that stands in for them.
  @ViewBuilder private var terminalArea: some View {
    if !session.hasTerminals {
      GoneWorktreeView(session: session)
    } else if let terminals = connection.terminals {
      VStack(spacing: 0) {
        if let note = Self.reconnectNote(session) {
          WarningBanner(note)
        }
        terminalPanes(terminals)
      }
    } else if let wait = Self.hostWait(session, asking: connection.asking) {
      VStack(spacing: 8) {
        switch wait {
        case .working(let text): ProgressView(text)
        case .idle(let text): Text(text).foregroundStyle(.secondary)
        }
        if let error = connection.error { Text(error).secondaryCaption().textSelection(.enabled) }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let error = connection.error {
      TerminalErrorView(error: error, ui: ui)
    } else {
      ProgressView("Opening terminals…").frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  /// The Claude terminal and the shell. A new connection of a host's link gives new terminals, and the `id` then
  /// makes SwiftUI create new panes that attach through it.
  private func terminalPanes(_ terminals: Terminals) -> some View {
    HSplitView {
      VStack(spacing: 0) {
        paneLabel(session.runningAgent.displayName) {
          if session.shellClosed == true {
            Button("Open Shell") { model.setShellOpen(session.id, true) }
              .help("Start a shell in the session's folder beside the \(session.runningAgent.displayName) terminal")
          }
          ReplyDiagramsButton(texts: model.diagramTexts(for: session), kind: session.kind)
        }
        .task(id: TriageDetail.replyKey(session)) { model.loadReply(session) }
        TerminalPane(
          command: terminals.attachCommand(.claude),
          onExit: session.host == nil ? nil : { [started = Date()] in reattachRemote(terminals, started: started) },
          takesFocus: model.terminalFocus == session.id,
          onFocus: { [model, id = session.id] in model.releaseTerminalFocus(id) }, newlineOnShiftReturn: true,
          loadBlockSources: { [model, id = session.id, kind = session.kind] done in
            model.loadBlockSources(id, kind: kind, then: done)
          },
          turn: Self.turn(session, sbdAnswers: model.unreachable == nil),
          stopped: session.showsStoppedClaude,
          wake: session.wakesOnTerminalInput ? { [model, id = session.id] in model.wake(id) } : nil,
          capture: Self.canHoldInput(session) ? model.terminalCapture(for: session.id) : nil,
          onView: { [model, id = session.id] in model.setClaudePane($0, for: id) },
          acceptsDrops: Self.acceptsDrops(session, .claude),
          insert: { [model, id = session.id] in model.terminalInsert(for: id) },
          onInserted: { [model, id = session.id] in model.terminalInserts[id] = nil }
        )
        .overlay(alignment: .bottom) {
          HeldInputOverlay(
            store: model.held, id: session.id, waitReason: session.queued == true ? session.reason : nil,
            dismiss: { model.dismissHeldNotice(session.id) })
        }
      }
      .id(ui.terminalRetry)
      .frame(minWidth: SessionView.claudeMinWidth, idealWidth: 760)
      if session.shellClosed != true {
        VStack(spacing: 0) {
          paneLabel("Shell") {
            Button {
              model.setShellOpen(session.id, false)
            } label: {
              Image(systemName: "xmark")
            }
            .accessibilityLabel("Close Shell")
            .help("Close the shell. Typing exit or pressing Ctrl-D in it closes it too.")
          }
          TerminalPane(
            command: terminals.attachCommand(.shell),
            onExit: { [started = Date()] in reattachShell(terminals, started: started) },
            acceptsDrops: Self.acceptsDrops(session, .shell))
        }
        .id(ui.shellAttach)
        .frame(minWidth: SessionView.shellMinWidth, idealWidth: 360)
      }
    }
    .id(terminals)
  }

  /// What stands in for the terminals of a session on a host.
  enum HostWait: Equatable {
    /// sbd or the connection works toward the terminals, so a spinner shows with the text.
    case working(String)
    /// The summary shows no work toward the terminals, and sbd answered the connection's request.
    case idle(String)
  }

  /// What the terminal area shows for a session without terminals while the link to its host is down or sbd prepares
  /// the host, or nil for any other session. `asking` says whether the connection's request is under way.
  static func hostWait(_ session: SessionSummary, asking: Bool) -> HostWait? {
    guard let host = session.host, !session.linkUp || session.preparing == true else { return nil }
    guard session.preparing == true || asking || session.link == .connecting else {
      return .idle("Not connected to \(host).")
    }
    return .working(session.linkUp ? "Preparing \(session.box ?? host)…" : "Connecting to \(host)…")
  }

  /// The line above the terminals of a session on a host while the link is down, or nil.
  static func reconnectNote(_ session: SessionSummary) -> String? {
    guard let host = session.host, !session.linkUp else { return nil }
    return "Reconnecting to \(host)… The terminals attach again once the link is back."
  }

  nonisolated static let claudeMinWidth: CGFloat = 320
  nonisolated static let shellMinWidth: CGFloat = 200

  /// The group whose conversations this view lists, for a group chat that is the selection. The Inbox shows a
  /// chat's terminal without selecting it, and lists no conversations there.
  private var conversationsGroup: String? {
    session.kind == .chat && model.selection == session.id ? session.chat : nil
  }

  /// The sum of the minimum widths of the terminal panes that `terminalArea` shows for `session`.
  static func terminalsMinWidth(_ session: SessionSummary) -> CGFloat {
    guard session.hasTerminals else { return 0 }
    return claudeMinWidth + (session.shellClosed == true ? 0 : shellMinWidth)
  }

  static let labelWidth: CGFloat = 44
  static let labelSpacing: CGFloat = 8
  static let labelPadding: CGFloat = 8

  /// Whether a drop on the pane pastes. A drop pastes a path on this Mac, which a pane on a host can't read. tmux
  /// discards input to the Claude pane while claude does not run.
  static func acceptsDrops(_ session: SessionSummary, _ pane: Pane) -> Bool {
    session.host == nil && (pane == .shell || session.live)
  }

  /// Whether the Claude pane holds what the user types while the session is stopped. sbd can't read codex's prompt, so
  /// it would refuse the held text.
  static func canHoldInput(_ session: SessionSummary) -> Bool { session.runningAgent == .claude }

  /// The turn as the Claude terminal's drawings need it. A subagent can show a permission dialog between two turns, and
  /// a drawing leaves out the comments of a command that the user is about to approve. While sbd doesn't answer, a turn
  /// can start without the app knowing.
  static func turn(_ session: SessionSummary, sbdAnswers: Bool) -> BlockSourcesFeed.Turn {
    let showsDialog = session.openPrompt || session.cards.contains(where: \.showsTerminalDialog)
    return BlockSourcesFeed.Turn(
      finished: sbdAnswers && !showsDialog ? session.finishedReply : nil, reply: session.lastReply,
      conversation: session.claudeSessionId)
  }

  /// Whether a pane attaches again after its process exited: the link is up, and sbd's terminals are still the ones
  /// that the pane attached to. Terminals from a new connection of the link made new panes already.
  static func reattaches(_ exited: Terminals, current: Terminals?, session: SessionSummary?) -> Bool {
    session?.linkUp == true && current == exited
  }

  /// The shell pane's tmux client exits when sbd ends the shell's tmux session. A shell that closed and
  /// opened again between two refreshes leaves `shellClosed` unchanged, so the pane attaches again
  /// while sbd still reports the shell open. The wait lets a closed shell reach the summary first. On a host, the
  /// pane's ssh can also exit because the host refuses it, so `AttachTries` limits those attaches.
  private func reattachShell(_ exited: Terminals, started: Date) {
    let id = session.id
    let lifetime = Date().timeIntervalSince(started)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [model, ui, connection] in
      // The Inbox shows a session without selecting it, so this finds the session by its id.
      let s = model.summary(id)
      guard s?.shellClosed != true, Self.reattaches(exited, current: connection.terminals, session: s) else { return }
      if s?.host == nil || ui.shellTries.attachesAgain(after: lifetime) { ui.shellAttach += 1 }
    }
  }

  /// The ssh of a host's Claude pane exits when the link's connection drops. The link can connect again between two
  /// refreshes of the summary, which then never shows it down, so the view asks sbd for the terminals again. Their
  /// route names the link's connection, so a new connection makes new panes. The ssh can also exit while the
  /// connection stays, and sbd then answers with the same terminals, so the Claude pane attaches again either way,
  /// as often as `AttachTries` allows.
  private func reattachRemote(_ exited: Terminals, started: Date) {
    let id = session.id
    let lifetime = Date().timeIntervalSince(started)
    // While the link is down, the change of `linkUp` runs the task again once it connects. An open now could start
    // a stopped box.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [model, ui, connection] in
      guard Self.reattaches(exited, current: connection.terminals, session: model.summary(id)) else { return }
      if ui.claudeTries.attachesAgain(after: lifetime) { ui.terminalRetry += 1 }
    }
  }

  /// Loads the remove options, then opens the remove sheet.
  private func requestRemoval() {
    let todos = TodoDeletion(session)
    Task {
      let options = await RemoveOptions.load(session)
      ui.removeOptions = options
      ui.deleteWorktree = options.worktree
      ui.deleteBranch = options.branch
      ui.removal = todos
    }
  }

  /// A confirmation dialog can't hold toggles, so the options are in a sheet.
  private func removeSheet(_ todos: TodoDeletion) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Remove \(session.name)?").font(.headline)
      Text("This stops claude and closes both terminals. The conversation's transcript stays.")
      if let message = todos.message { InlineText(plain: message) }
      if session.repo != nil, let options = ui.removeOptions {
        Toggle(
          isOn: Binding(
            get: { ui.deleteWorktree },
            set: {
              ui.deleteWorktree = $0
              if !$0 { ui.deleteBranch = false }
            })
        ) {
          Text(options.worktreeLabel(session))
        }
        .disabled(!options.worktreeEnabled)
        .help(
          options.onlySavedFiles
            ? "Refuses when the worktree is back."
            : "Refuses when the worktree has uncommitted files, or commits that are on no remote branch unless the PR is merged."
        )
        if let branch = session.branch {
          Toggle(isOn: $ui.deleteBranch) {
            Text("Delete the local branch \(branch)" + (options.branchNote.map { " (\($0))" } ?? ""))
          }
          .padding(.leading, 20)
          .disabled(!options.branchEnabled || !ui.deleteWorktree)
          .help("Refuses unless the session's PR is merged and the branch has no commit after it.")
        }
        if let note = options.savedFilesNote(session, deleting: ui.deleteWorktree) {
          Text(note).textSelection(.enabled)
        }
        Text(
          "A refusal removes nothing and shows the reason. If the branch fails its check again after the worktree is removed, the worktree and session are removed and the branch is kept."
        ).font(.caption).foregroundStyle(.secondary)
      } else {
        Text("The folder stays.")
      }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { ui.removal = nil }
          .keyboardShortcut(.cancelAction)
          .clickAnchor("session-remove-cancel")
        Button(todos.button("Remove Session"), role: .destructive) {
          ui.removal = nil
          if ui.deleteWorktree {
            model.delete(
              session.id, branch: ui.deleteBranch, onlySavedFiles: ui.removeOptions?.onlySavedFiles == true,
              resolve: todos.ids)
          } else {
            model.remove(session.id, resolve: todos.ids)
          }
        }
      }
    }
    .padding(20)
    .frame(width: 460)
    .onDisappear {
      ui.deleteWorktree = false
      ui.deleteBranch = false
    }
  }

  /// The text has a fixed width, so a pane's button is at the same place in every view. The button sits
  /// next to the text, so it stays visible when a narrow column cuts off the end of the label.
  private func paneLabel(_ text: String, @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
    HStack(spacing: SessionView.labelSpacing) {
      Text(text).font(.caption.bold()).foregroundStyle(.secondary)
        .frame(width: SessionView.labelWidth, alignment: .leading)
      trailing().buttonStyle(.borderless).font(.caption).controlSize(.small)
      Spacer()
    }
    .padding(.horizontal, SessionView.labelPadding)
    .padding(.vertical, 3)
    .background(.bar)
  }
}
