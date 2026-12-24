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
        ForEach(Array(SessionHeaderLine.links(for: session).enumerated()), id: \.element.kind) { i, item in
          // The commit counts belong to the branch before them, so no dot divides the two.
          if i > 0 && item.kind != .commits { Text("·").foregroundStyle(.tertiary).accessibilityHidden(true) }
          link(item)
        }
      }
      .secondaryCaption()
      CleanupNote(session: session).textSelection(.enabled)
      DoneWorktreeNote(session: session).textSelection(.enabled)
      BranchSwitchNote(session: session).textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .clickAnchor("session-header")
  }

  /// The branch, the folder, and the work item truncate first, then the PR's line. The repo, the issue, and the commit
  /// counts never truncate.
  @ViewBuilder private func link(_ item: SessionHeaderLine.Item) -> some View {
    switch item.kind {
    case .repo:
      Text(item.text).fontWeight(.medium).lineLimit(1).fixedSize().help(item.help).textSelection(.enabled)
    case .pr:
      HStack(spacing: 4) {
        if let url = item.url { Link(item.text, destination: url).lineLimit(1).help(item.help) }
        if let stack = session.stack { StackChip(stack: stack).fixedSize() }
        if let owners = session.pr?.codeOwners { CodeOwnerShield(status: owners).fixedSize() }
      }
      .layoutPriority(1)
    case .issue:
      IssueBadge(session: session).fixedSize()
    case .item:
      Group {
        if let url = item.url {
          Link(destination: url) { Text(verbatim: item.text) }
        } else {
          Text(verbatim: item.text).textSelection(.enabled)
        }
      }
      .lineLimit(1)
      .truncationMode(.middle)
      .help(item.help)
      .accessibilityLabel("Work item \(item.text)")
      .clickAnchor("session-item")
    case .branch, .folder:
      HStack(spacing: 3) {
        if item.kind == .branch {
          Image(systemName: "arrow.triangle.branch").imageScale(.small).accessibilityHidden(true)
        }
        Text(item.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
      }
      .help(item.help)
    case .commits:
      Text(item.text).monospacedDigit().lineLimit(1).fixedSize().help(item.help).textSelection(.enabled)
    }
  }
}

/// What the header shows beside the name and on its line of links.
enum SessionHeaderLine {
  struct Item: Equatable {
    enum Kind: Hashable { case repo, pr, issue, item, branch, folder, commits }
    var kind: Kind
    var text: String
    var help: String
    var url: URL?
  }

  /// Whether the session's agent runs, and the permission mode when sbd knows it.
  static func caption(for s: SessionSummary) -> String {
    let run = "\(s.runningAgent.rawValue) \(s.live ? "running" : "stopped")"
    return s.permissionMode.map { "\(run) · \(PermissionMode.title($0)) mode" } ?? run
  }

  /// The repo, the PR, the issue, the work item, the branch, and the branch's commit counts, in that order. The folder
  /// shows in place of a missing branch, and names itself in the branch's help otherwise. A PR whose url is not https
  /// has no link, so it is left out.
  static func links(for s: SessionSummary) -> [Item] {
    var items: [Item] = []
    if let repo = RepoLabels.label(for: s) {
      items.append(Item(kind: .repo, text: repo, help: "The repo this session works in"))
    }
    if let pr = s.pr, let url = pr.link {
      var item = Item(kind: .pr, text: pr.line, help: "\(pr.repo): \(pr.title)", url: url)
      if let source = pr.source {
        item.text += pr.sourceSuffix
        item.help +=
          source == "events"
          ? "\nsbd learns of this PR's changes from GitHub Event Streams." : "\nsbd polls GitHub for this PR's changes."
      }
      items.append(item)
    }
    if let issues = s.issues, !issues.isEmpty {
      items.append(
        Item(
          kind: .issue, text: IssueBadge.label(for: issues, prRepo: s.pr?.repo, prHost: s.pr?.gitlabHost),
          help: IssueBadge.tooltip(for: issues, prRepo: s.pr?.repo, prHost: s.pr?.gitlabHost)))
    }
    if let work = s.item?.value {
      let help = ["Work item \(work.id)", work.title].compactMap { $0 }.joined(separator: ": ")
      items.append(Item(kind: .item, text: work.id, help: help, url: work.url.flatMap { URL(httpsOnly: $0) }))
    }
    if let branch = s.branch {
      items.append(Item(kind: .branch, text: branch, help: "Folder: \(s.cwd)"))
      if let commits = commits(for: s) { items.append(commits) }
    } else {
      items.append(Item(kind: .folder, text: s.cwd, help: "The session's folder"))
    }
    return items
  }

  /// The commits ahead of the base as "↑1" and behind it as "↓3", leaving out a count of 0. Nil when both are 0.
  /// Without a count from the folder, an open PR's commit count stands for the commits ahead. A finished PR's count
  /// says nothing about the branch, which may have moved on.
  static func commits(for s: SessionSummary) -> Item? {
    let ahead = s.divergence?.ahead ?? (s.pr?.state == .open ? s.pr?.commitCount : nil) ?? 0
    let behind = s.divergence?.behind ?? 0
    let text = [ahead > 0 ? "↑\(ahead)" : nil, behind > 0 ? "↓\(behind)" : nil].compactMap { $0 }
    guard !text.isEmpty else { return nil }
    let item = { (help: String) in Item(kind: .commits, text: text.joined(separator: " "), help: help) }
    guard let d = s.divergence else { return item("\(commitCount(ahead)) on the PR") }
    let counts =
      switch (ahead > 0, behind > 0) {
      case (true, true): "\(commitCount(ahead)) ahead of \(d.base) and \(behind) behind it"
      case (true, false): "\(commitCount(ahead)) ahead of \(d.base)"
      default: "\(commitCount(behind)) behind \(d.base)"
      }
    return item(counts + ", as of the folder's last fetch")
  }

  private static func commitCount(_ n: Int) -> String { "\(n) \(n == 1 ? "commit" : "commits")" }
}
