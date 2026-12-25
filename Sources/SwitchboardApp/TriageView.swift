import SwiftUI
import SwitchboardCore

/// The right pane of the Inbox: the session's decision card, and a field that
/// talks to the session itself. The terminals are behind a toggle.
struct TriageDetail: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  @State private var sidePanelShown = false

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
      SessionHeader(
        session: session, placement: pane == .terminal ? .inboxTerminal : .inboxCard, sidePanelShown: sidePanelShown)
      if pane == .terminal {
        SessionView(session: session, showsHeader: false)
      } else {
        Divider()
        DetailPane {
          VStack(alignment: .leading, spacing: 14) {
            if session.removal?.state == .failed {
              InlineText(plain: session.reason).foregroundStyle(.secondary).textSelection(.enabled)
              FailedRemovalActions(session: session)
              reply
            } else if let due = session.pauseDue {
              PauseSummary(session: session, due: due)
              PauseDueActions(session: session, due: due)
              reply
            } else if let item = session.triage {
              if item.source == .report {
                Label("From background follow-through", systemImage: "gearshape.2")
                  .font(.caption).foregroundStyle(.secondary)
              }
              PauseBanner(session: session)
              DecisionCard(session: session, item: item, step: step)
            } else {
              working
              reply
            }
            KeptRepliesSection(session: session)
          }
          .padding(16)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        if let list = session.stepList {
          Divider()
          DecisionStepBar(session: session, list: list, step: step)
        }
        Divider()
        if session.waitsToStart {
          // A follow-up has no claude to message yet.
          StartButton(session: session).padding(8)
        } else if session.needsWorktreeResume {
          // sbd refuses a message until a resume brings the worktree back.
          ResumeWorktreeButton(session: session).padding(8)
        } else if session.runsClaude {
          MessageField(session: session.id, draft: model.inboxDraft(for: session), ref: session.triage?.ref)
            .padding(8)
        }
      }
    }
    .onPreferenceChange(SidePanelShown.self) { [$sidePanelShown] in $sidePanelShown.wrappedValue = $0 }
    .task(id: Self.replyKey(session)) { model.loadReply(session) }
    .referenceRepo(session)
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
      InlineText(plain: session.state == .working ? "Working: \(session.reason)" : session.reason)
        .foregroundStyle(.secondary)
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

/// The Inbox's detail pane, which scrolls the whole card. It puts its scroll proxy in the environment, so text boxes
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
