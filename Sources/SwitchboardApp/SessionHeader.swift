import SwiftUI
import SwitchboardCore

/// The top of a session view and of the Inbox detail: the name and state, the reason, where the session works, and its
/// PR, issue, and work item. The session's actions are in the window toolbar, which `SessionToolbarItems` fills.
struct SessionHeader: View {
  enum Placement {
    case session
    /// Above the Inbox's card, which states the reason itself.
    case inboxCard
    /// Above the terminals that the Inbox shows in place of the card.
    case inboxTerminal
  }

  /// How much of line one the header's width has room for.
  private enum LineRoom {
    case full
    /// The agent's status and the account are in the state badge's popover.
    case compact
    /// As `compact`, with Open and Terminal in a menu.
    case menu
  }

  private static let padding: CGFloat = 12
  /// The width under which the Inbox header's line one moves its captions out, and under which the repo and the branch
  /// leave the reason's line.
  private static let compactWidth: CGFloat = 620
  /// The width under which the Inbox header's Open and Terminal move into a menu.
  private static let menuWidth: CGFloat = 400

  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  var placement = Placement.session
  /// The group whose conversations a Conversations menu lists, for a group chat whose view has no room for the
  /// conversations column. Nil shows no menu.
  var conversationsMenu: String?

  var body: some View {
    let facts = SessionInfo(session: session).facts
    let place = facts.filter(\.kind.isPlace)
    let links = facts.filter { !$0.kind.isPlace }
    VStack(alignment: .leading, spacing: 4) {
      if placement == .session {
        lineOne(.full)
      } else {
        ViewThatFits(in: .horizontal) {
          fits(from: Self.compactWidth) { lineOne(.full) }
          fits(from: Self.menuWidth) { lineOne(.compact) }
          lineOne(.menu)
        }
      }
      if placement == .inboxCard {
        factLine(place)
      } else {
        // Half of a narrow line has no room for a branch, so the place then takes its own line.
        ViewThatFits(in: .horizontal) {
          fits(from: Self.compactWidth) {
            ReasonLine {
              reason
              HStack(spacing: 6) { items(place) }.secondaryCaption()
            }
          }
          VStack(alignment: .leading, spacing: 4) {
            reason
            factLine(place)
          }
        }
      }
      if !links.isEmpty { factLine(links) }
      CleanupNote(session: session).textSelection(.enabled)
      BranchSwitchNote(session: session).textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, Self.padding)
    .padding(.vertical, 8)
    .clickAnchor("session-header")
  }

  /// Makes `ViewThatFits` pick `content` when the header is at least `width` wide, whatever the length of its texts.
  private func fits(from width: CGFloat, @ViewBuilder content: () -> some View) -> some View {
    content().frame(minWidth: 0, idealWidth: width - 2 * Self.padding, maxWidth: .infinity, alignment: .leading)
  }

  private var reason: some View {
    InlineText(plain: session.reason).foregroundStyle(.secondary)
      .lineLimit(1)
      .truncationMode(.tail)
      .help(session.reason)
      .textSelection(.enabled)
  }

  private func lineOne(_ room: LineRoom) -> some View {
    let name = placement == .session ? session.name : model.inboxName(session)
    return HStack(spacing: 8) {
      // Selectable text shows its own right-click menu in place of a context menu. Copy Link is in the Session menu.
      Text(name).font(.title3.bold())
        .lineLimit(1)
        .truncationMode(.tail)
        .help(name)
        .textSelection(.enabled)
      if room == .full || !session.runsClaude {
        StateBadge(state: session.state).fixedSize()
      } else {
        StateBadgeButton(session: session).fixedSize()
      }
      // The host's name truncates before the caption beside it.
      HostBadge(session: session, showsName: true)
      if room == .full && session.runsClaude {
        AgentCaption(session: session).fixedSize().clickAnchor("session-agent")
      }
      Spacer(minLength: 8)
      // The toolbar has no room for Notes at 1024 pt.
      NotesButton(session: session, always: true).fixedSize()
      // These controls truncate or drop to an icon before they push the row past the header's width.
      if session.kind.offersAccountAndServers && room == .full {
        SessionAccountControl(session: session).lineLimit(1)
      }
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

  /// Wraps to as many lines as the facts need, so none is hidden.
  private func factLine(_ facts: [SessionInfo.Fact]) -> some View {
    WrappingRow(spacing: 6, lineSpacing: 4) { items(facts) }.secondaryCaption()
  }

  /// One view for each fact. The commit counts share the branch's view, so that a wrap can't separate them. A dot
  /// follows a fact instead of leading the next one, so that a wrapped line never starts with a dot.
  private func items(_ facts: [SessionInfo.Fact]) -> some View {
    let commits = facts.first { $0.kind == .commits }
    let shown = facts.filter { $0.kind != .commits }
    return ForEach(Array(shown.enumerated()), id: \.element.kind) { i, fact in
      HStack(spacing: 6) {
        view(fact)
        if fact.kind == .branch, let commits { view(commits) }
        if i + 1 < shown.count && !shown[i + 1].kind.continuesPR {
          Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
        }
      }
      // Where the facts share one line, the branch or the folder truncates first.
      .layoutPriority(fact.kind == .branch || fact.kind == .folder ? 0 : 1)
    }
  }

  /// A fact that is wider than its line truncates, and its help has the full text. The stack, the code owners, and the
  /// commit counts never truncate.
  @ViewBuilder private func view(_ fact: SessionInfo.Fact) -> some View {
    switch fact.kind {
    case .repo:
      Text(fact.text).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(fact.help)
        .textSelection(.enabled)
    case .pr:
      if let url = fact.url {
        Link(fact.text, destination: url).lineLimit(1)
          .accessibilityLabel(PRLink.accessibilityLabel(fact.text))
          .prBriefPopover(session, help: fact.help)
      }
    case .head:
      Text(fact.text).lineLimit(1).truncationMode(.middle).help(fact.help).textSelection(.enabled)
    case .stack:
      if let stack = session.stack { StackChip(stack: stack).fixedSize() }
    case .codeOwners:
      if let owners = session.pr?.codeOwners { CodeOwnerShield(status: owners).fixedSize() }
    case .issue:
      IssueBadge(session: session)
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

/// The reason and the session's place on one line. When both don't fit, the place shrinks first, down to half the
/// line, and then the reason does.
struct ReasonLine: Layout {
  static let spacing: CGFloat = 12

  static func widths(reason: CGFloat, place: CGFloat, line: CGFloat) -> (reason: CGFloat, place: CGFloat) {
    let room = max(line - spacing, 0)
    guard reason + place > room else { return (reason, place) }
    let shrunk = min(place, max(room - reason, room / 2))
    return (room - shrunk, shrunk)
  }

  private func sizes(_ subviews: Subviews, width: CGFloat?) -> [ViewDimensions] {
    let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
    let widths = Self.widths(reason: ideal[0], place: ideal[1], line: width ?? .infinity)
    return zip(subviews, [widths.reason, widths.place]).map {
      $0.dimensions(in: ProposedViewSize(width: $1, height: nil))
    }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let sizes = sizes(subviews, width: proposal.width)
    let above = sizes.map { $0[.firstTextBaseline] }.max() ?? 0
    let below = sizes.map { $0.height - $0[.firstTextBaseline] }.max() ?? 0
    return CGSize(width: sizes[0].width + Self.spacing + sizes[1].width, height: above + below)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let sizes = sizes(subviews, width: proposal.width)
    let baseline = bounds.minY + (sizes.map { $0[.firstTextBaseline] }.max() ?? 0)
    var x = bounds.minX
    for (subview, size) in zip(subviews, sizes) {
      subview.place(
        at: CGPoint(x: x, y: baseline - size[.firstTextBaseline]),
        proposal: ProposedViewSize(width: size.width, height: size.height))
      x += size.width + Self.spacing
    }
  }
}

/// Whether the session's agent runs, and its permission mode.
private struct AgentCaption: View {
  let session: SessionSummary

  var body: some View {
    Text(SessionHeaderLine.caption(for: session)).secondaryCaption().textSelection(.enabled)
  }
}

/// The state badge of a narrow header. A click opens a popover with the agent's status and the account.
private struct StateBadgeButton: View {
  let session: SessionSummary
  @State private var showing = false

  var body: some View {
    Button {
      showing = true
    } label: {
      StateBadge(state: session.state)
    }
    .buttonStyle(.plain)
    .help("\(SessionHeaderLine.caption(for: session)). Click for the account.")
    .accessibilityHint(SessionHeaderLine.caption(for: session))
    .clickAnchor("session-state")
    .popover(isPresented: $showing, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: Spacing.small) {
        AgentCaption(session: session)
        if session.kind.offersAccountAndServers { SessionAccountControl(session: session) }
      }
      .padding(Spacing.medium)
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
  /// Whether the session's agent runs, and the permission mode when sbd knows it.
  static func caption(for s: SessionSummary) -> String {
    let run = "\(s.runningAgent.rawValue) \(s.live ? "running" : "stopped")"
    return s.permissionMode.map { "\(run) · \(PermissionMode.title($0)) mode" } ?? run
  }
}
