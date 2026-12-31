import SwiftUI
import SwitchboardCore

/// The top of a session view and of the Inbox detail, in three parts: the name, the state, and how the session runs,
/// then where the work is, then the status and a chip for each problem. The session's actions are in the window toolbar,
/// which `SessionToolbarItems` fills.
struct SessionHeader: View {
  enum Placement {
    case session
    /// Above the Inbox's card, which states the reason itself.
    case inboxCard
    /// Above the terminals that the Inbox shows in place of the card.
    case inboxTerminal
  }

  /// What line one has room for.
  private enum LineRoom {
    case full
    /// How the session runs is at the start of line two.
    case compact
    /// As `compact`, with Open and Terminal in a menu.
    case menu

    /// The width that line one keeps for the name.
    var nameWidth: CGFloat { self == .full ? 160 : 90 }
  }

  private static let padding: CGFloat = 12
  /// The width under which the Inbox header's Open and Terminal move into a menu. A wider header moves them too when
  /// they don't fit.
  private static let menuWidth: CGFloat = 400
  /// The width that the status keeps beside the problem chips. In less room, the chips take their own line.
  private static let statusWidth: CGFloat = 220
  private static let factSpacing: CGFloat = 6

  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  var placement = Placement.session
  /// The group whose conversations a Conversations menu lists, for a group chat whose view has no room for the
  /// conversations column. Nil shows no menu.
  var conversationsMenu: String?

  var body: some View {
    // A wait can become overdue while the summary stays the same.
    TimelineView(.everyMinute) { _ in content(now: nowMs()) }
  }

  private func content(now: Int64) -> some View {
    let info = SessionInfo(session: session)
    let run = info.runFacts
    let work = info.facts
    let problems = info.problems(now: now)
    return VStack(alignment: .leading, spacing: 4) {
      ViewThatFits(in: .horizontal) {
        facts(run, work, .full)
        IdealAtLeast(width: Self.menuWidth - 2 * Self.padding) { facts(run, work, .compact) }
        facts(run, work, .menu)
      }
      statusLine(problems)
      CleanupNote(session: session).textSelection(.enabled)
      DoneWorktreeNote(session: session).textSelection(.enabled)
      BranchSwitchNote(session: session).textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, Self.padding)
    .padding(.vertical, 8)
    .appSurface(Surface.detail)
    .clickAnchor("session-header")
  }

  /// Lines one and two. The ideal width of line two is 0, so `ViewThatFits` measures only line one.
  private func facts(_ run: [SessionInfo.Fact], _ work: [SessionInfo.Fact], _ room: LineRoom) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      lineOne(room, run)
      let shown = (room == .full ? [] : run) + work
      if !shown.isEmpty {
        WrappingRow(spacing: Self.factSpacing, lineSpacing: 2) { items(shown) }
          .secondaryCaption()
          .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  /// The status and the problem chips, on one line when they fit. The Inbox's card says the status itself.
  @ViewBuilder private func statusLine(_ problems: [SessionProblem]) -> some View {
    let status = SessionStatus(session: session)
    let chips = ForEach(problems) { ProblemChip(session: session, problem: $0) }
    let wrapped = WrappingRow(spacing: 6, lineSpacing: 4) { chips }
    if placement == .inboxCard {
      if !problems.isEmpty { wrapped }
    } else if problems.isEmpty {
      status
    } else {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          status
            .frame(minWidth: 0, idealWidth: Self.statusWidth, maxWidth: .infinity, alignment: .leading)
          HStack(spacing: 6) { chips }.fixedSize()
        }
        VStack(alignment: .leading, spacing: 4) {
          status
          wrapped
        }
      }
    }
  }

  private func lineOne(_ room: LineRoom, _ runFacts: [SessionInfo.Fact]) -> some View {
    let name = placement == .session ? session.name : model.inboxName(session)
    return HStack(spacing: 8) {
      // Selectable text shows its own right-click menu in place of a context menu. Copy Link is in the Session menu.
      Text(name).font(TypeScale.name.font)
        .lineLimit(1)
        .truncationMode(.tail)
        .help(name)
        .textSelection(.enabled)
        .frame(idealWidth: room.nameWidth, alignment: .leading)
      StateBadge(state: session.state).fixedSize()
      if room == .full && !runFacts.isEmpty {
        HStack(spacing: Self.factSpacing) { items(runFacts) }.secondaryCaption().fixedSize()
      }
      Spacer(minLength: 8)
      // The toolbar has no room for Notes at 1024 pt.
      NotesButton(session: session, always: true).fixedSize()
      if placement != .inboxCard { terminalControls }
      if placement != .session { InboxHeaderButtons(session: session, inMenu: room == .menu) }
    }
  }

  /// The controls that act on the session's terminal, so they show only beside it.
  @ViewBuilder private var terminalControls: some View {
    if session.kind.offersAccountAndServers && session.kind.runsInManagerFolder { MCPServerMenu(session: session) }
    if session.kind == .manager { ManagerHeaderControls(session: session) }
    if model.showsOperatorControls(session) { OperatorHeaderControls(session: session) }
    if let group = conversationsMenu { GroupConversationsMenu(group: group, current: session.id) }
  }

  /// One view for each fact. The commit counts share the branch's view, so that a wrap can't separate them. A dot
  /// divides the facts about how the session runs. It follows a fact, so that a wrapped line never starts with a dot.
  private func items(_ facts: [SessionInfo.Fact]) -> some View {
    let commits = facts.first { $0.kind == .commits }
    let shown = facts.filter { $0.kind != .commits }
    return ForEach(Array(shown.enumerated()), id: \.element.kind) { i, fact in
      let dotted = fact.kind.isRun && i + 1 < shown.count && shown[i + 1].kind.isRun
      HStack(spacing: Self.factSpacing) {
        view(fact)
        if fact.kind == .branch, let commits { view(commits) }
        if dotted { Text("·").foregroundStyle(.tertiary).accessibilityHidden(true) }
      }
      .padding(.trailing, dotted || i + 1 == shown.count ? 0 : 8)
    }
  }

  /// A fact that is wider than its line truncates, and its help has the full text. The PR wraps instead, so
  /// that its whole status shows. The stack, the code owners, and the commit counts never truncate.
  @ViewBuilder private func view(_ fact: SessionInfo.Fact) -> some View {
    switch fact.kind {
    case .host:
      HostBadge(session: session, showsName: true)
    case .agent:
      Text(fact.text).lineLimit(1).help(fact.help).textSelection(.enabled)
        .clickAnchor("session-agent")
    case .account:
      SessionAccountControl(session: session).lineLimit(1)
    case .project, .head:
      Text(fact.text).lineLimit(1).truncationMode(.middle).help(fact.help).textSelection(.enabled)
    case .repo:
      Text(fact.text).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(fact.help)
        .textSelection(.enabled)
    case .pr:
      if let url = fact.url {
        // A `Link` ignores a text alignment that is set on it, so the label sets its own.
        HStack(alignment: .firstTextBaseline, spacing: 3) {
          Image(systemName: "arrow.triangle.pull").accessibilityHidden(true)
          Link(destination: url) { Text(verbatim: fact.text).multilineTextAlignment(.leading) }
            .accessibilityLabel(PRLink.accessibilityLabel(fact.text))
            .help(fact.help)
        }
      }
    case .stack:
      if let stack = session.stack { StackChip(stack: stack).fixedSize() }
    case .codeOwners:
      if let owners = session.pr?.codeOwners { CodeOwnerShield(status: owners).fixedSize() }
    case .issue:
      HStack(spacing: 3) {
        Image(systemName: "smallcircle.filled.circle").imageScale(.small).accessibilityHidden(true)
        IssueBadge(session: session)
      }
    case .item:
      Group {
        if let url = fact.url {
          Link(destination: url) { Text(verbatim: fact.text) }
        } else {
          Text(verbatim: fact.text).textSelection(.enabled)
        }
      }
      .lineLimit(1)
      .truncationMode(.middle)
      .help(fact.help)
      .accessibilityLabel("Work item \(fact.text)")
      .clickAnchor("session-item")
    case .branch, .folder:
      HStack(spacing: 3) {
        if fact.kind == .branch {
          Image(systemName: "arrow.triangle.branch").imageScale(.small).accessibilityHidden(true)
        }
        Text(fact.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
      }
      .help(fact.help)
    case .commits:
      Text(fact.text).monospacedDigit().lineLimit(1).fixedSize().help(fact.help).textSelection(.enabled)
    }
  }
}

/// Reports its content's ideal width, or `width` when that is larger. `ViewThatFits` then picks it only in a room that
/// is at least `width` wide and that fits the content.
private struct IdealAtLeast: Layout {
  let width: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let size = subviews[0].sizeThatFits(proposal)
    return CGSize(width: proposal.width ?? max(size.width, width), height: size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
  }
}

/// What the session does or waits for. While it runs a shell command, a click shows the command.
private struct SessionStatus: View {
  let session: SessionSummary
  @State private var showing = false

  var body: some View {
    let reason = session.plainReason
    let text = InlineText(plain: reason).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
    if let running = session.runningCommand {
      Button {
        showing = true
      } label: {
        text.contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Show the command")
      .clickAnchor("session-status")
      .popover(isPresented: $showing, arrowEdge: .bottom) {
        ScrollView {
          Text(verbatim: running.command)
            .font(CaptionStyle.monospaced.scaledFont)
            .foregroundStyle(.primary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.medium)
        }
        .frame(width: 420)
        .frame(maxHeight: 240)
        .fixedSize(horizontal: false, vertical: true)
      }
    } else {
      text.help(reason).textSelection(.enabled)
    }
  }
}

/// Open and Terminal at the end of the Inbox header, as buttons or in a menu.
private struct InboxHeaderButtons: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let inMenu: Bool

  var body: some View {
    if inMenu {
      Menu {
        buttons
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("Open the session, or show its terminals")
      .accessibilityLabel("Session actions")
      .clickAnchor("inbox-header-menu")
    } else {
      HStack(spacing: 8) { buttons }
        .toggleStyle(.button)
        .controlSize(.small)
        .fixedSize()
    }
  }

  @ViewBuilder private var buttons: some View {
    Button("Open") { model.selection = session.id }
      .help("Show the session in the sidebar, with its terminals")
    Toggle("Terminal", isOn: $model.showingTerminal)
      .disabled(!session.runsClaude)
      .help(
        session.waitsToStart
          ? "A follow-up has no terminals until it starts"
          : !session.runsClaude
            ? "A docket review has no terminals"
            : "Show the session's Claude terminal and shell in place of its summary")
  }
}

/// What the header shows beside the name.
enum SessionHeaderLine {
  /// The permission mode, such as "auto". A Codex session, or one whose agent is stopped, names its agent first. Nil
  /// for a running Claude whose mode sbd does not know.
  static func mode(for s: SessionSummary) -> String? {
    let agent =
      s.live ? (s.runningAgent == .claude ? nil : s.runningAgent.rawValue) : "\(s.runningAgent.rawValue) stopped"
    let parts = [agent, s.permissionMode.map(PermissionMode.title)].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  /// Whether the session's agent runs, and the permission mode when sbd knows it.
  static func caption(for s: SessionSummary) -> String {
    let run = "\(s.runningAgent.rawValue) \(s.live ? "running" : "stopped")"
    return s.permissionMode.map { "\(run) · \(PermissionMode.title($0)) mode" } ?? run
  }
}
