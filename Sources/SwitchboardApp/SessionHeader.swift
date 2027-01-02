import SwiftUI
import SwitchboardCore

/// The top of a session view and of the Inbox detail, in three parts: the name, the state, and how the session runs,
/// then where the work is, then the status and a chip for each problem. The session's buttons are at the end of its first
/// line. The header sits in the window's title bar, so its empty parts drag the window.
struct SessionHeader: View {
  enum Placement {
    case session
    /// Above the Inbox's card, which states the reason itself.
    case inboxCard
    /// Above the terminals that the Inbox shows in place of the card.
    case inboxTerminal
  }

  private static let padding: CGFloat = 12
  /// The width that the status keeps beside the problem chips. In less room, the chips take their own line.
  private static let statusWidth: CGFloat = 220

  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  var placement = Placement.session
  /// The group whose conversations a Conversations menu lists, for a group chat whose view has no room for the
  /// conversations column. Nil shows no menu.
  var conversationsMenu: String?
  var sidePanel: SidePanelToggle?
  /// Asks for the session's removal. Nil leaves out the session's actions.
  var requestRemoval: (() -> Void)?

  var body: some View {
    // A wait can become overdue while the summary stays the same.
    TimelineView(.everyMinute) { _ in content(now: nowMs()) }
  }

  private func content(now: Int64) -> some View {
    let info = SessionInfo(session: session)
    let problems = info.problems(now: now, holder: model.operatorSession)
    return VStack(alignment: .leading, spacing: 4) {
      facts(info)
      statusLine(problems)
      CleanupNote(session: session).textSelection(.enabled)
      DoneWorktreeNote(session: session).textSelection(.enabled)
      BranchSwitchNote(session: session).textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, Self.padding)
    .padding(.vertical, 8)
    .dragsWindow()
    .appSurface(Surface.detail)
    .clickAnchor("session-header")
  }

  /// Lines one and two.
  private func facts(_ info: SessionInfo) -> some View {
    let name = placement == .session ? session.name : model.inboxName(session)
    return HeaderFactsLayout {
      // Selectable text shows its own right-click menu in place of a context menu. Copy Link is in the Session menu.
      Text(name).font(TypeScale.name.font)
        .lineLimit(1)
        .truncationMode(.tail)
        .help(name)
        .textSelection(.enabled)
        .layoutValue(key: HeaderPart.self, value: .name)
      StateBadge(state: session.state).fixedSize().layoutValue(key: HeaderPart.self, value: .state)
      items(info.runFacts, part: .run)
      items(info.facts, part: .work)
      HStack(spacing: 8) {
        NotesButton(session: session, always: true).fixedSize()
        if placement != .inboxCard { terminalControls }
        if let sidePanel {
          SessionHeaderActions(session: session, sidePanel: sidePanel, requestRemoval: requestRemoval)
        }
      }
      .layoutValue(key: HeaderPart.self, value: .controls)
      if placement != .session {
        ViewThatFits(in: .horizontal) {
          InboxHeaderButtons(session: session, inMenu: false)
          InboxHeaderButtons(session: session, inMenu: true)
        }
        .layoutValue(key: HeaderPart.self, value: .inboxButtons)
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

  /// The controls that act on the session's terminal, so they show only beside it.
  @ViewBuilder private var terminalControls: some View {
    if session.kind.offersAccountAndServers && session.kind.runsInManagerFolder { MCPServerMenu(session: session) }
    if session.kind == .manager { ManagerHeaderControls(session: session) }
    if model.showsOperatorControls(session) { OperatorHeaderControls(session: session) }
    if let group = conversationsMenu { GroupConversationsMenu(group: group, current: session.id) }
  }

  /// One view for each fact. The commit counts share the branch's view, so that a wrap can't separate them. A dot
  /// divides the facts about how the session runs. It follows a fact, so that a wrapped line never starts with a dot.
  private func items(_ facts: [SessionInfo.Fact], part: HeaderPart.Value) -> some View {
    let commits = facts.first { $0.kind == .commits }
    let shown = facts.filter { $0.kind != .commits }
    return ForEach(shown, id: \.kind) { fact in
      HStack(spacing: HeaderFactsLayout.dotSpacing) {
        view(fact)
        if fact.kind == .branch, let commits { view(commits) }
        if part == .run, fact.kind != shown.last?.kind {
          Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
        }
      }
      .secondaryCaption()
      .layoutValue(key: HeaderPart.self, value: part)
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

/// What a child of `HeaderFactsLayout` is.
private struct HeaderPart: LayoutValueKey {
  enum Value { case name, state, run, work, controls, inboxButtons }
  static let defaultValue = Value.work
}

/// The header's first two lines. How the session runs is on line one, or at the start of line two when line one has no
/// room for it. One layout places both, because a choice between whole views would close an open Notes popover and lose
/// its text whenever the room changes.
private struct HeaderFactsLayout: Layout {
  /// The space on each side of a dot.
  static let dotSpacing: CGFloat = 6
  private static let factSpacing: CGFloat = 14
  private static let lineSpacing: CGFloat = 4
  private static let spacing: CGFloat = 8
  /// The space that line one keeps before the controls.
  private static let controlsGap: CGFloat = 16
  /// The width under which Open and Terminal move into a menu. A wider header moves them too when they don't fit.
  private static let menuWidth: CGFloat = 376
  /// The width that a longer name keeps while how the session runs is beside it, and while it is not.
  private static let nameWidth: (withRun: CGFloat, alone: CGFloat) = (160, 90)

  private typealias Child = (view: LayoutSubview, size: CGSize)

  private struct Lines {
    /// The children of line one from the leading edge, and those that end at its trailing edge.
    var leading: [Child] = []
    var trailing: [Child] = []
    var second: [LayoutSubview] = []

    var firstHeight: CGFloat { (leading + trailing).map(\.size.height).max() ?? 0 }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
    let lines = lines(subviews, width: width ?? .infinity)
    let second = Self.flow.size(lines.second, limit: width ?? .infinity)
    let first = Self.width(lines.leading) + Self.controlsGap + Self.width(lines.trailing)
    return CGSize(
      width: width ?? max(first, second.width),
      height: lines.firstHeight + (lines.second.isEmpty ? 0 : Self.lineSpacing + second.height))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let lines = lines(subviews, width: bounds.width)
    let height = lines.firstHeight
    func place(_ children: [Child], from start: CGFloat) {
      for (i, child) in children.enumerated() {
        let before = i == 0 ? 0 : Self.width(Array(children[..<i])) + Self.gap(children[i - 1].view, child.view)
        child.view.place(
          at: CGPoint(x: start + before, y: bounds.minY + (height - child.size.height) / 2),
          proposal: ProposedViewSize(child.size))
      }
    }
    place(lines.leading, from: bounds.minX)
    place(lines.trailing, from: bounds.maxX - Self.width(lines.trailing))
    Self.flow.place(
      lines.second, at: CGPoint(x: bounds.minX, y: bounds.minY + height + Self.lineSpacing), limit: bounds.width)
  }

  private static let flow = WrappingFlow(lineSpacing: 2) { gap($0, $1, other: factSpacing) }

  /// The space between two neighbors. A dot is between two facts about how the session runs.
  private static func gap(_ a: LayoutSubview, _ b: LayoutSubview, other: CGFloat = spacing) -> CGFloat {
    a[HeaderPart.self] == .run && b[HeaderPart.self] == .run ? dotSpacing : other
  }

  private static func width(_ children: [Child]) -> CGFloat {
    children.map(\.size.width).reduce(0, +)
      + zip(children, children.dropFirst()).map { gap($0.view, $1.view) }.reduce(0, +)
  }

  private func lines(_ subviews: Subviews, width: CGFloat) -> Lines {
    let parts = Dictionary(grouping: subviews) { $0[HeaderPart.self] }
    func ideal(_ part: HeaderPart.Value) -> [Child] {
      (parts[part] ?? []).map { ($0, $0.sizeThatFits(.unspecified)) }
    }
    guard let name = ideal(.name).first, let state = ideal(.state).first, let controls = ideal(.controls).first
    else { return Lines() }
    let run = ideal(.run)
    let buttons = ideal(.inboxButtons)

    /// The width that is left for the name.
    func room(_ run: [Child], _ trailing: [Child]) -> CGFloat {
      width - Self.spacing - Self.width([state] + run) - Self.controlsGap - Self.width(trailing)
    }
    func line(_ run: [Child], _ trailing: [Child]) -> Lines {
      let nameWidth = max(min(name.size.width, room(run, trailing)), 0)
      return Lines(
        leading: [(name.view, CGSize(width: nameWidth, height: name.size.height)), state] + run, trailing: trailing,
        second: (run.isEmpty ? parts[.run] ?? [] : []) + (parts[.work] ?? []))
    }

    // The session view has no Open and Terminal, so its width sets no limit.
    let wide = width >= Self.menuWidth || buttons.isEmpty
    if wide, room(run, [controls] + buttons) >= min(Self.nameWidth.withRun, name.size.width) {
      return line(run, [controls] + buttons)
    }
    let needed = min(Self.nameWidth.alone, name.size.width)
    if wide, room([], [controls] + buttons) >= needed { return line([], [controls] + buttons) }
    let menu = buttons.map { ($0.view, $0.view.sizeThatFits(.zero)) }
    let missing = max(needed - room([], [controls] + menu), 0)
    let limit = ProposedViewSize(width: max(controls.size.width - missing, 0), height: nil)
    return line([], [missing == 0 ? controls : (controls.view, controls.view.sizeThatFits(limit))] + menu)
  }
}

/// What the session does or waits for. While it runs a shell command, a click shows the command.
struct SessionStatus: View {
  let session: SessionSummary
  /// The text before the status, such as the card's "Working: ".
  var prefix = ""
  /// The header keeps the status on one line, and the card wraps it.
  var wraps = false
  @State private var showing = false

  var body: some View {
    let reason = prefix + session.plainReason
    let text = InlineText(plain: reason, links: session.runningCommand == nil)
      .secondaryText().lineLimit(wraps ? nil : 1).truncationMode(.tail)
    if let running = session.runningCommand {
      Button {
        showing = true
      } label: {
        text.contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("\(reason)\nClick to show the command")
      .clickAnchor("session-status")
      .popover(isPresented: $showing, arrowEdge: .bottom) {
        ScrollView {
          Text(verbatim: running.command)
            .font(CaptionStyle.monospaced.font)
            .foregroundStyle(.primary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.medium)
        }
        .clickAnchor("session-command")
        .frame(width: 420)
        .frame(maxHeight: 240)
        .fixedSize(horizontal: false, vertical: true)
        .popoverSurface()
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
      .help("Show the session in Sessions or Chats, with its terminals")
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
