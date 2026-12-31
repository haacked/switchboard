import SwiftUI
import SwitchboardCore

struct InboxView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    VStack(spacing: 0) {
      if !model.planProposals.isEmpty {
        PlanProposalList(proposals: model.planProposals)
          .appSurface(Surface.list)
        Divider()
      }
      let gone = model.goneSessionDrafts
      if !gone.isEmpty {
        KeptDraftsStrip(drafts: gone)
          .appSurface(Surface.list)
        Divider()
      }
      sessions
    }
  }

  @ViewBuilder
  private var sessions: some View {
    if model.triage.isEmpty && model.currentInboxItem == nil {
      let hidden = model.hiddenNeedingYou
      let hiddenKept = model.hiddenKeptText
      let scope = model.filter.scope
      ContentUnavailableView {
        Label(emptyTitle, systemImage: "checkmark.circle")
      } description: {
        Text(Self.emptyMessage(hiddenNeedingYou: hidden, hiddenKeptText: hiddenKept, scope: scope))
      } actions: {
        if hidden > 0 || hiddenKept > 0 { Button("Show All") { model.showAll() } }
        Button("Show Board") { model.show(.board) }
      }
    } else {
      ListDetailSplit(widthKey: "listWidth.inbox") {
        // The list stays mounted under the empty state. A new list would take the focus from the detail's message
        // field when an item arrives, and ⌘L would have no list to focus.
        TriageList()
          .appSurface(Surface.list)
          .overlay {
            if model.inboxRows.isEmpty {
              ContentUnavailableView(emptyTitle, systemImage: "checkmark.circle")
            }
          }
      } detail: {
        if let id = model.currentInboxItem, let session = model.sessions.first(where: { $0.id == id }) {
          VStack(spacing: 0) {
            // The detail keeps an answered item while Claude works on it, so the banner says that it left the list.
            if model.leftInboxItem != nil {
              LeftInboxBanner(session: session, hasNext: !model.triage.isEmpty)
                .appSurface(Surface.detail)
              Divider()
            }
            TriageDetail(session: session).id(session.id)
          }
        } else {
          ContentUnavailableView("Select an item", systemImage: "tray")
        }
      }
    }
  }

  private var emptyTitle: String {
    Self.emptyTitle(
      hiddenNeedingYou: model.hiddenNeedingYou, hiddenKeptText: model.hiddenKeptText, scope: model.filter.scope,
      hasPlanProposals: !model.planProposals.isEmpty)
  }

  /// The empty Inbox's title. It adds "in these orgs", "in these projects", or "in these orgs and projects" when the
  /// filter hides sessions that need the user or hold kept text.
  static func emptyTitle(
    hiddenNeedingYou: Int, hiddenKeptText: Int, scope: SessionFilter.Scope?, hasPlanProposals: Bool
  ) -> String {
    let subject = hasPlanProposals ? "No session" : "Nothing"
    guard hiddenNeedingYou > 0 || hiddenKeptText > 0, let scope else { return "\(subject) needs you" }
    return "\(subject) in these \(scope.selection) needs you"
  }

  /// The line under the empty Inbox's title. It gives how many sessions that need the user the filter hides, else how
  /// many with kept text. With neither, it says what the Inbox lists.
  static func emptyMessage(hiddenNeedingYou: Int, hiddenKeptText: Int, scope: SessionFilter.Scope?) -> String {
    let n = hiddenNeedingYou > 0 ? hiddenNeedingYou : hiddenKeptText
    guard n > 0, let scope else { return "Sessions show here when they need an answer, an approval, or a decision." }
    let sessions = n == 1 ? "1 session" : "\(n) sessions"
    let has =
      if hiddenNeedingYou > 0 {
        n == 1 ? "needs you" : "need you"
      } else {
        "\(n == 1 ? "holds" : "hold") text that you typed and didn't send"
      }
    return switch scope {
    case .orgs: "\(sessions) in \(n == 1 ? "an org" : "orgs") the filter hides \(has)."
    case .groups: "\(sessions) in \(n == 1 ? "a project" : "projects") the filter hides \(has)."
    case .both: "\(sessions) that the filters hide \(has)."
    }
  }
}

/// One row for each session that needs you, then one for each that Claude
/// can continue, then one for each other session that holds kept text.
/// No Claude output appears here, only what the user does.
/// While the list has focus, j and k move to the next and previous item
/// around the ends, ↓ and ↑ move and stop at the ends, and Return goes into
/// the item's Claude terminal.
struct TriageList: View {
  @EnvironmentObject var model: BoardModel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var focused: Bool

  var body: some View {
    let items = model.triage
    let kept = model.keptTextSessions
    let current = model.currentInboxItem
    let repos = model.repoLabels
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 2) {
          ForEach(Triage.sections(items)) { section in
            ListSectionHeader(title: section.title, count: section.sessions.count)
            ForEach(section.sessions) { row($0, current: current, repos: repos) }
          }
          if !kept.isEmpty {
            ListSectionHeader(title: "Kept text", count: kept.count)
            ForEach(kept) { s in
              row(
                s, current: current, repos: repos,
                title: KeptDraft.summary(model.keptDrafts(of: s.id)))
            }
          }
        }
        .padding(.vertical, 6)
      }
      .listKeys(.inbox, $focused, model: model) {
        model.moveInbox(by: $0, wrap: $1)
      } open: {
        model.focusTerminal()
      }
      .onChange(of: model.inboxJumps, initial: true) {
        // The rows have no layout yet when the Inbox replaces the Board. A scroll
        // right away often does nothing, so this waits 0.3 s.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
          if let id = model.currentInboxItem { proxy.scrollTo(id, reduceMotion: reduceMotion) }
        }
      }
    }
  }

  private func row(_ s: SessionSummary, current: String?, repos: [String: String], title: String? = nil) -> some View {
    TriageRow(session: s, repo: repos[s.id], current: s.id == current, title: title).id(s.id)
      .simultaneousGesture(TapGesture().onEnded { focused = true })
  }
}

struct TriageRow: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let repo: String?
  let current: Bool
  /// Replaces the title of the session's item.
  var title: String?

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      StateGlyph(state: session.state)
        .padding(.top, 2)
        .help(session.state.title)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        InlineText(plain: title ?? session.inboxTitle, links: false).fontWeight(.medium).lineLimit(2)
        HStack(spacing: Spacing.xSmall) {
          HostBadge(session: session)
          if let group = Self.groupLabel(for: session) {
            // The caption beside the chip truncates first.
            GroupChip(name: group).layoutPriority(1)
          }
          Text(
            [repo, model.inboxName(session), ago(session.since)]
              .compactMap { $0 }.joined(separator: " · ")
          )
          .secondaryCaption()
          .lineLimit(1)
        }
      }
      Spacer(minLength: 0)
      if session.hasNewReply { NewReplyMark() }
      IssueBadge(session: session)
      NotesButton(session: session)
    }
    .listRowChrome(current: current, highlighted: session.isHighlighted)
    .hoverCard(session, activeAccount: model.activeAccountFolder, card: model.hoverCard)
    .onTapGesture { model.inboxFocus = session.id }
    .contextMenu { SessionMenuItems(session: session) }
    .accessibilityElement(children: .combine)
    .accessibilityValue(session.state.title)
    .highlightAccessibility(session.isHighlighted)
    .accessibilityAddTraits(current ? .isSelected : [])
  }

  /// The name of the session's group, or nil when the session has no group or is not a work session. A group chat's
  /// name already names its group.
  static func groupLabel(for session: SessionSummary) -> String? {
    guard session.kind == .work, let name = session.groupName, !name.isEmpty else { return nil }
    return name
  }
}

/// A group's name in a gray capsule on an Inbox row. A long name truncates at `maxTextWidth`, or sooner in a narrow
/// row.
struct GroupChip: View {
  static let maxTextWidth: CGFloat = 140
  let name: String

  var body: some View {
    ShrinkingCapLayout(limit: Self.maxTextWidth) {
      Text(verbatim: name).lineLimit(1).truncationMode(.tail)
    }
    .grayPill()
    .help("Project: \(name)")
    .accessibilityLabel("Project \(name)")
  }
}

/// Sizes its one child to the narrowest of the child's natural width, `limit`, and the width its parent proposes.
/// `frame(maxWidth:)` would instead take the whole proposed width up to `limit`, so a short name would sit in a wide
/// capsule.
private struct ShrinkingCapLayout: Layout {
  let limit: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let child = subviews.first else { return .zero }
    let natural = child.sizeThatFits(.unspecified)
    let width = min(limit, proposal.width ?? .infinity)
    if natural.width <= width { return natural }
    return child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
  }
}

/// The line above an Inbox item that is no longer in the Inbox, such as one Claude works on after an answer. The
/// header below it has the Open button.
struct LeftInboxBanner: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let hasNext: Bool

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "arrow.uturn.right.circle").foregroundStyle(.secondary).accessibilityHidden(true)
      Text(Self.message(session.state)).secondaryText().lineLimit(1)
      Spacer(minLength: 0)
      if hasNext {
        Button("Next Item") { model.moveToNextInboxItem() }.fixedSize()
          .help("Show the first item that still needs you")
      }
    }
    .font(.callout)
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
  }

  /// What the banner says for a session in `state`.
  static func message(_ state: AttentionState) -> String { "Left the Inbox: \(state.title)" }
}
