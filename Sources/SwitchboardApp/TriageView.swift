import SwiftUI
import SwitchboardCore

/// The right pane of the Inbox: the session's decision card, and a field that
/// talks to the session itself. The terminals are behind a toggle.
struct TriageDetail: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  @AppStorage(SidePanel.inboxKey) private var showsPanelBeside = false
  @AppStorage(CardDetails.recentEventsKey) private var showsRecentEvents = false
  /// The step view, the step bar, and the ask field share one focus, because they are in different parts of the pane.
  @FocusState private var decisionFocus: DecisionFocus?
  /// Set while the ask field opens because the user asked for it.
  @State private var askTakesFocus = false
  @State private var panelPlacement = SidePanel.Placement.over

  enum Pane { case terminal, summary }

  /// An unstarted follow-up and a docket row have no terminals, so they show their summary whatever the toggle says.
  /// A failed removal shows its summary too, because the summary holds Retry and Keep.
  static func pane(for session: SessionSummary, showingTerminal: Bool) -> Pane {
    showingTerminal && !session.waitsToStart && session.runsClaude && session.removal?.state != .failed
      ? .terminal : .summary
  }

  struct ReplyKey: Hashable {
    var session: String
    var reply: String?
    var since: Int64
  }

  /// When the pane reads the session's reply again: for each new `lastReply`, and on each change of state.
  static func replyKey(_ session: SessionSummary) -> ReplyKey {
    ReplyKey(session: session.id, reply: session.lastReply, since: session.since)
  }

  var body: some View {
    let pane = Self.pane(for: session, showingTerminal: model.showingTerminal)
    VStack(spacing: 0) {
      if pane == .terminal {
        SessionView(session: session, inboxShowsPanel: $showsPanelBeside)
      } else {
        SessionHeader(
          session: session, placement: .inboxCard,
          sidePanel: SidePanelToggle(session: session.id, placement: panelPlacement, showsBeside: $showsPanelBeside))
        Divider().surfaceLine()
        SidePanelSplit(
          session: session, showsBeside: showsPanelBeside, placement: $panelPlacement,
          contentMinWidth: { _ in ListDetailSplit<EmptyView, EmptyView>.detailMinWidth },
          focusContent: { model.requestListFocus() }, reply: replyPanel
        ) { _, _ in
          VStack(spacing: 0) { card }
            .appSurface(Surface.detail)
        }
      }
    }
    .task(id: Self.replyKey(session)) { model.loadReply(session) }
    .referenceRepo(session)
  }

  private var replyPanel: ReplyPanel? {
    session.shownItem.flatMap {
      DecisionCard.replyPanel(of: $0, on: session, model: model, showsRecentEvents: showsRecentEvents)
    }
  }

  /// The decision card, and under it the step bar and the message field.
  @ViewBuilder private var card: some View {
    DetailPane {
      VStack(alignment: .leading, spacing: 14) {
        switch session.inboxContent {
        case .failedRemoval:
          InlineText(plain: session.reason).secondaryText().textSelection(.enabled)
          FailedRemovalActions(session: session)
          reply
        case .pauseDue(let due):
          PauseSummary(session: session, due: due)
          PauseDueActions(session: session, due: due)
          reply
        case .item(let item):
          if item.source == .report {
            Label("From background follow-through", systemImage: "gearshape.2")
              .secondaryCaption()
          }
          PauseBanner(session: session)
          DecisionCard(
            session: session, item: item, step: step, decisionFocus: $decisionFocus, openAsk: openAsk,
            replyPanel: replyPanel)
        case .noItem:
          working
          reply
        }
        KeptDraftsSection(session: session)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .inboxColumn()
      .padding(.vertical, 20)
    }
    if let list = session.stepList {
      Divider().surfaceLine()
      DecisionStepBar(session: session, list: list, step: step, openAsk: openAsk)
        .inboxColumn()
        .onKeyPress(phases: .down) { pressed($0, in: list) }
    }
    Divider().surfaceLine()
    if let list = session.stepList, let decision = decision(of: list),
      model.asksDecision(session: session.id, ref: list.ref, decision: decision.number)
    {
      DecisionAskField(
        session: session.id, list: list, decision: decision,
        draft: model.askDraft(session: session.id, ref: list.ref, decision: decision.number, about: decision),
        focus: $decisionFocus, takesFocus: $askTakesFocus
      )
      .id("\(list.ref)/\(decision.number)")
      .inboxColumn()
      .padding(.vertical, 8)
      .onKeyPress(phases: .down) { pressed($0, in: list) }
    } else if session.waitsToStart {
      // A follow-up has no claude to message yet.
      StartButton(session: session).padding(8)
    } else if session.needsWorktreeResume {
      // sbd refuses a message until a resume brings the worktree back.
      ResumeWorktreeButton(session: session).padding(8)
    } else if session.runsClaude {
      MessageField(session: session.id, draft: model.inboxDraft(for: session), ref: session.triage?.ref)
        .inboxColumn()
        .padding(.vertical, 8)
    }
  }

  /// Handles a decision key while a button under the card has the keyboard focus, because the step view gets no key
  /// then. Submit has its own shortcut.
  private func pressed(_ press: KeyPress, in list: DecisionList) -> KeyPress.Result {
    DecisionActions(model: model, session: session.id, list: list, step: step)
      .handle(press, focus: $decisionFocus, openAsk: openAsk, submit: nil)
  }

  private func decision(of list: DecisionList) -> PendingDecision? {
    DecisionActions(model: model, session: session.id, list: list, step: step).decision
  }

  /// Opens the field that asks about the current decision, or moves the keyboard to the open one.
  private func openAsk() {
    guard let list = session.stepList, let decision = decision(of: list) else { return }
    if model.asksDecision(session: session.id, ref: list.ref, decision: decision.number) {
      decisionFocus = .ask(ref: list.ref, decision: decision.number)
    } else {
      askTakesFocus = true
      model.setAsksDecision(true, session: session.id, ref: list.ref, decision: decision.number)
    }
  }

  /// The step that the card's decision view shows, which `BoardModel` keeps so that it survives leaving the item.
  private var step: Binding<DecisionStep?> {
    let id = session.id
    let ref = session.stepList?.ref
    return Binding(
      get: { ref.flatMap { model.decisionStep(session: id, ref: $0) } },
      set: { step in if let ref { model.setDecisionStep(step, session: id, ref: ref) } })
  }

  private var working: some View {
    HStack(spacing: 8) {
      if session.state == .working { ProgressView().controlSize(.small) }
      SessionStatus(session: session, prefix: session.state == .working ? "Working: " : "", wraps: true)
      if session.acknowledged == true { AcknowledgeButton(session: session) }
    }
  }

  @ViewBuilder
  private var reply: some View {
    if let text = model.reply(for: session), !text.isEmpty {
      LastReplySection(text: text).padding(.top, 4)
    }
  }
}

extension View {
  /// Centers the Inbox's card, and the controls under it, in one column.
  func inboxColumn() -> some View {
    frame(maxWidth: 660).padding(.horizontal, 24).frame(maxWidth: .infinity)
  }
}

/// A pane that scrolls its whole content, such as the Inbox's card. It puts its scroll proxy in the environment, so text boxes
/// in it drop their own height caps.
struct DetailPane<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView { content }
        .environment(\.detailScroll, proxy)
    }
  }
}
