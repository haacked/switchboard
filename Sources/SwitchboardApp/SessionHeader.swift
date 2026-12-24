import SwiftUI
import SwitchboardCore

/// The top of a session view: the name and state, the reason, and one line of links. The session's actions are in
/// the window toolbar, which `SessionToolbarItems` fills.
struct SessionHeader: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  /// The group whose conversations a Conversations menu lists, for a group chat whose view has no room for the
  /// conversations column. Nil shows no menu.
  let conversationsMenu: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        // Selectable text shows its own right-click menu in place of a context menu. Copy Link is in the Session menu.
        Text(session.name).font(.title3.bold())
          .lineLimit(1)
          .truncationMode(.tail)
          .help(session.name)
          .textSelection(.enabled)
        StateBadge(state: session.state).fixedSize()
        // The host's name truncates before the caption beside it.
        HostBadge(session: session, showsName: true)
        Text(SessionHeaderLine.caption(for: session))
          .secondaryCaption()
          .fixedSize()
          .textSelection(.enabled)
          .clickAnchor("session-agent")
        Spacer(minLength: 8)
        // The toolbar has no room for Notes at 1024 pt.
        NotesButton(session: session, always: true).fixedSize()
        // These controls truncate or drop to an icon before they push the row past the header's width.
        if session.kind.offersAccountAndServers {
          SessionAccountControl(session: session).lineLimit(1)
          if session.kind.runsInManagerFolder { MCPServerMenu(session: session) }
        }
        if session.kind == .manager { ManagerHeaderControls(session: session) }
        if model.showsOperatorControls(session) { OperatorHeaderControls(session: session) }
        if let group = conversationsMenu { GroupConversationsMenu(group: group, current: session.id) }
      }
      InlineText(plain: session.reason).foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
        .help(session.reason)
        .textSelection(.enabled)
      HStack(spacing: 6) {
        ForEach(Array(SessionInfo(session: session).facts.enumerated()), id: \.element.kind) { i, fact in
          // The commit counts belong to the branch before them, so no dot divides the two.
          if i > 0 && fact.kind != .commits { Text("·").foregroundStyle(.tertiary).accessibilityHidden(true) }
          link(fact)
        }
      }
      .secondaryCaption()
      CleanupNote(session: session).textSelection(.enabled)
      BranchSwitchNote(session: session).textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .clickAnchor("session-header")
  }

  /// The branch, the folder, and the work item truncate first, then the PR's line. The repo, the issue, and the commit
  /// counts never truncate.
  @ViewBuilder private func link(_ fact: SessionInfo.Fact) -> some View {
    switch fact.kind {
    case .repo:
      Text(fact.text).fontWeight(.medium).lineLimit(1).fixedSize().help(fact.help).textSelection(.enabled)
    case .pr:
      HStack(spacing: 4) {
        if let url = fact.url {
          Link(fact.text, destination: url).lineLimit(1).prBriefPopover(session, help: fact.help)
        }
        if let stack = session.stack { StackChip(stack: stack).fixedSize() }
        if let owners = session.pr?.codeOwners { CodeOwnerShield(status: owners).fixedSize() }
      }
      .layoutPriority(1)
    case .issue:
      IssueBadge(session: session).fixedSize()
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

/// What the header shows beside the name.
enum SessionHeaderLine {
  /// Whether the session's agent runs, and the permission mode when sbd knows it.
  static func caption(for s: SessionSummary) -> String {
    let run = "\(s.runningAgent.rawValue) \(s.live ? "running" : "stopped")"
    return s.permissionMode.map { "\(run) · \(PermissionMode.title($0)) mode" } ?? run
  }
}
